// Reusable gaming shell controls for Ocean Drive.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

namespace OceanDrive
{
    static class Draw
    {
        public static Image LoadResourceImage(string name)
        {
            try
            {
                using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream(name))
                {
                    if (stream == null) return null;
                    MemoryStream copy = new MemoryStream();
                    stream.CopyTo(copy);
                    copy.Position = 0;
                    return Image.FromStream(copy);
                }
            }
            catch (Exception)
            {
                return null;
            }
        }
        public static GraphicsPath RoundRect(Rectangle bounds, int radius)
        {
            GraphicsPath path = new GraphicsPath();
            int w = Math.Max(1, bounds.Width);
            int h = Math.Max(1, bounds.Height);
            int d = Math.Min(Math.Max(1, radius * 2), Math.Min(w, h));
            if (d <= 2)
            {
                path.AddRectangle(bounds);
                return path;
            }
            Rectangle arc = new Rectangle(bounds.X, bounds.Y, d, d);
            path.AddArc(arc, 180, 90);
            arc.X = bounds.Right - d;
            path.AddArc(arc, 270, 90);
            arc.Y = bounds.Bottom - d;
            path.AddArc(arc, 0, 90);
            arc.X = bounds.Left;
            path.AddArc(arc, 90, 90);
            path.CloseFigure();
            return path;
        }

        public static void FillRoundRect(Graphics g, Brush brush, Rectangle bounds, int radius)
        {
            using (GraphicsPath path = RoundRect(bounds, radius))
                g.FillPath(brush, path);
        }

        public static void DrawRoundRect(Graphics g, Pen pen, Rectangle bounds, int radius)
        {
            using (GraphicsPath path = RoundRect(bounds, radius))
                g.DrawPath(pen, path);
        }
    }

    class LauncherPage
    {
        public string Key;
        public string Group;
        public string Title;
        public string Subtitle;
        public string Glyph;
        public Panel Content;
        public NavButton Button;
    }

    class NavButton : Control
    {
        bool selected;
        bool hovered;
        string glyph = "";
        string badge = "";
        Color badgeColor = Theme.Cyan;

        public NavButton()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
            Cursor = Cursors.Hand;
            Font = Theme.Body;
            TabStop = true;
            Size = new Size(192, 38);
        }

        public bool Selected
        {
            get { return selected; }
            set
            {
                if (selected == value) return;
                selected = value;
                Invalidate();
            }
        }

        public string Glyph
        {
            get { return glyph; }
            set { glyph = value ?? ""; Invalidate(); }
        }

        public void SetBadge(string text, Color color)
        {
            badge = text ?? "";
            badgeColor = color;
            Invalidate();
        }

        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnMouseLeave(e); }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Enter || e.KeyCode == Keys.Space)
            {
                OnClick(EventArgs.Empty);
                e.Handled = true;
            }
            base.OnKeyDown(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);

            if (selected)
            {
                using (LinearGradientBrush bg = new LinearGradientBrush(rect,
                    Color.FromArgb(58, Theme.Accent), Color.FromArgb(24, Theme.SurfaceAlt), 0f))
                {
                    Draw.FillRoundRect(g, bg, rect, 7);
                }
                using (Pen border = new Pen(Color.FromArgb(120, Theme.Accent), 1f))
                    Draw.DrawRoundRect(g, border, rect, 7);

                Rectangle bar = new Rectangle(3, 8, 4, Math.Max(8, Height - 16));
                using (SolidBrush barBrush = new SolidBrush(Theme.Accent))
                    Draw.FillRoundRect(g, barBrush, bar, 2);
            }
            else if (hovered)
            {
                using (SolidBrush bg = new SolidBrush(Theme.SurfaceAlt))
                    Draw.FillRoundRect(g, bg, rect, 7);
                using (Pen border = new Pen(Theme.Border, 1f))
                    Draw.DrawRoundRect(g, border, rect, 7);
            }

            if (Focused)
            {
                using (Pen focusPen = new Pen(Theme.Cyan, 1f))
                    Draw.DrawRoundRect(g, focusPen, Rectangle.Inflate(rect, -1, -1), 6);
            }

            int left = 14;
            if (glyph.Length > 0)
            {
                Color glyphColor = selected ? Theme.Accent : hovered ? Theme.Text : Theme.Dim;
                TextRenderer.DrawText(g, glyph, Theme.CardTitle, new Rectangle(left, 0, 22, Height),
                    glyphColor, TextFormatFlags.VerticalCenter | TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPrefix);
                left += 24;
            }

            int rightPad = 10;
            if (badge.Length > 0)
            {
                Size badgeSize = TextRenderer.MeasureText(badge, Theme.Kicker);
                int bw = badgeSize.Width + 10;
                int bh = Math.Max(16, Height - 20);
                Rectangle bRect = new Rectangle(Width - bw - 10, (Height - bh) / 2, bw, bh);
                using (SolidBrush bb = new SolidBrush(Color.FromArgb(42, badgeColor)))
                    Draw.FillRoundRect(g, bb, bRect, bh / 2);
                using (Pen bp = new Pen(Color.FromArgb(140, badgeColor), 1f))
                    Draw.DrawRoundRect(g, bp, bRect, bh / 2);
                TextRenderer.DrawText(g, badge, Theme.Kicker, bRect, badgeColor,
                    TextFormatFlags.VerticalCenter | TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPrefix);
                rightPad += bw + 6;
            }

            Font textFont = selected ? Scaling.Font("Segoe UI", 10f, FontStyle.Bold) : Theme.Body;
            Color textColor = selected ? Theme.Text : hovered ? Theme.Text : Theme.Dim;
            Rectangle textRect = new Rectangle(left, 0, Math.Max(20, Width - left - rightPad), Height);
            TextRenderer.DrawText(g, Text, textFont, textRect, textColor,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }
    }

    class GamingCard : Panel
    {
        Color accentColor = Color.Empty;
        bool topStripe;

        public GamingCard()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            BackColor = Theme.Panel;
        }

        public Color AccentStripe
        {
            get { return accentColor; }
            set { accentColor = value; Invalidate(); }
        }

        public bool TopStripe
        {
            get { return topStripe; }
            set { topStripe = value; Invalidate(); }
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            // Filled in OnPaint inside rounded region; paint parent BackColor outside corners.
            Color bg = Parent != null ? Parent.BackColor : Theme.Back;
            using (SolidBrush b = new SolidBrush(bg))
                e.Graphics.FillRectangle(b, ClientRectangle);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);

            using (SolidBrush fill = new SolidBrush(BackColor))
                Draw.FillRoundRect(g, fill, rect, 10);

            using (Pen border = new Pen(Theme.Border, 1f))
                Draw.DrawRoundRect(g, border, rect, 10);

            if (!accentColor.IsEmpty)
            {
                if (topStripe)
                {
                    Rectangle stripe = new Rectangle(12, 1, Math.Max(24, Width - 24), 3);
                    using (LinearGradientBrush sb = new LinearGradientBrush(stripe,
                        accentColor, Color.FromArgb(40, accentColor), 0f))
                        g.FillRectangle(sb, stripe);
                }
                else
                {
                    Rectangle stripe = new Rectangle(1, 14, 3, Math.Max(16, Height - 28));
                    using (SolidBrush sb = new SolidBrush(accentColor))
                        Draw.FillRoundRect(g, sb, stripe, 2);
                }
            }
        }
    }

    class HeroBanner : Control
    {
        string versionText = "";
        string gpuText = "";
        string statusTag = "READY";
        Color statusColor = Theme.Good;

        public HeroBanner()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            BackColor = Theme.Panel;
        }

        public string VersionText
        {
            get { return versionText; }
            set { versionText = value ?? ""; Invalidate(); }
        }

        public string GpuText
        {
            get { return gpuText; }
            set { gpuText = value ?? ""; Invalidate(); }
        }

        public void SetStatus(string label, Color color)
        {
            statusTag = label ?? "";
            statusColor = color;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);

            using (GraphicsPath clip = Draw.RoundRect(rect, 12))
            {
                g.SetClip(clip);

                // Deep neon-noir skyline backdrop
                using (LinearGradientBrush bg = new LinearGradientBrush(rect,
                    Color.FromArgb(24, 21, 44), Color.FromArgb(48, 18, 42), 25f))
                {
                    g.FillRectangle(bg, rect);
                }

                // Glowing sunset orb on right horizon
                int sunSize = Math.Max(90, Height - 32);
                Rectangle sunRect = new Rectangle(Width - sunSize - 32, (Height - sunSize) / 2 - 4, sunSize, sunSize);
                using (LinearGradientBrush sunBrush = new LinearGradientBrush(sunRect,
                    Color.FromArgb(95, Theme.Gold), Color.FromArgb(75, Theme.Accent), 90f))
                {
                    g.FillEllipse(sunBrush, sunRect);
                }

                // Subtle synthwave horizon lines across lower third
                int horizonY = (int)(Height * 0.62f);
                using (Pen gridPen = new Pen(Color.FromArgb(26, Theme.Cyan), 1f))
                {
                    for (int i = 0; i < 6; i++)
                    {
                        int y = horizonY + i * Math.Max(6, (Height - horizonY) / 6);
                        g.DrawLine(gridPen, 0, y, Width, y);
                    }
                }

                // Subtle palm/city silhouette blocks on right
                using (SolidBrush city = new SolidBrush(Color.FromArgb(135, 12, 11, 20)))
                {
                    int rx = Width - 220;
                    int[] widths = { 22, 16, 30, 18, 28, 14, 24, 34 };
                    int[] heights = { 46, 72, 58, 92, 66, 48, 84, 52 };
                    int cx = rx;
                    for (int i = 0; i < widths.Length && cx < Width; i++)
                    {
                        int bh = Math.Min(Height - 16, heights[i]);
                        g.FillRectangle(city, cx, Height - bh, widths[i], bh);
                        cx += widths[i] + 4;
                    }
                }

                // Left dark readability scrim
                using (LinearGradientBrush scrim = new LinearGradientBrush(
                    new Rectangle(0, 0, (int)(Width * 0.72f), Height),
                    Color.FromArgb(215, 14, 13, 24), Color.FromArgb(0, 14, 13, 24), 0f))
                {
                    g.FillRectangle(scrim, 0, 0, (int)(Width * 0.72f), Height);
                }

                g.ResetClip();
            }

            using (Pen border = new Pen(Theme.BorderBright, 1f))
                Draw.DrawRoundRect(g, border, rect, 12);

            int pad = 26;
            // Top badge row: version pill + readiness pill
            int bx = pad;
            int by = 26;
            if (versionText.Length > 0)
                bx = DrawChip(g, bx, by, "v" + versionText, Theme.Gold) + 8;
            if (statusTag.Length > 0)
                DrawChip(g, bx, by, statusTag, statusColor);

            // Title
            Font titleFont = Scaling.Font("Bahnschrift SemiBold", 32f, FontStyle.Bold);
            Rectangle titleRect = new Rectangle(pad, 62, Width - pad * 2, 58);
            TextRenderer.DrawText(g, "OCEAN DRIVE", titleFont, titleRect, Theme.Text,
                TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            if (gpuText.Length > 0)
            {
                Rectangle gpuRect = new Rectangle(pad + 2, Height - 42, Width - pad * 2, 24);
                TextRenderer.DrawText(g, "GPU: " + gpuText, Theme.Body, gpuRect, Theme.Cyan,
                    TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }

        static int DrawChip(Graphics g, int x, int y, string text, Color color)
        {
            Size s = TextRenderer.MeasureText(text, Theme.Kicker);
            int w = s.Width + 14;
            int h = 21;
            Rectangle r = new Rectangle(x, y, w, h);
            using (SolidBrush bg = new SolidBrush(Color.FromArgb(44, color)))
                Draw.FillRoundRect(g, bg, r, h / 2);
            using (Pen border = new Pen(Color.FromArgb(145, color), 1f))
                Draw.DrawRoundRect(g, border, r, h / 2);
            TextRenderer.DrawText(g, text, Theme.Kicker, r, color,
                TextFormatFlags.VerticalCenter | TextFormatFlags.HorizontalCenter | TextFormatFlags.NoPrefix);
            return x + w;
        }
    }

    class PillBadge : Control
    {
        string caption = "";
        string value = "";
        Color accent = Theme.Cyan;

        public PillBadge()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            Size = new Size(192, 52);
        }

        public void Set(string newCaption, string newValue, Color newAccent)
        {
            caption = newCaption ?? "";
            value = newValue ?? "";
            accent = newAccent;
            Invalidate();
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

            using (SolidBrush fill = new SolidBrush(Theme.SurfaceAlt))
                Draw.FillRoundRect(g, fill, rect, 8);
            using (Pen border = new Pen(Theme.Border, 1f))
                Draw.DrawRoundRect(g, border, rect, 8);

            // Status indicator dot
            using (SolidBrush dot = new SolidBrush(accent))
                g.FillEllipse(dot, 12, 13, 7, 7);

            Rectangle capRect = new Rectangle(24, 7, Math.Max(20, Width - 32), 18);
            TextRenderer.DrawText(g, caption.ToUpperInvariant(), Theme.Kicker, capRect, Theme.Dim,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            Rectangle valRect = new Rectangle(12, 24, Math.Max(20, Width - 22), Math.Max(18, Height - 28));
            TextRenderer.DrawText(g, value, Scaling.Font("Segoe UI", 10f, FontStyle.Bold), valRect, Theme.Text,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }
    }

    class ToggleSwitch : Control
    {
        bool isChecked;
        bool hovered;
        Color onColor = Theme.Cyan;

        public event EventHandler CheckedChanged;

        public ToggleSwitch()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
            Size = new Size(46, 24);
            Cursor = Cursors.Hand;
            TabStop = true;
        }

        public bool Checked
        {
            get { return isChecked; }
            set
            {
                if (isChecked == value) return;
                isChecked = value;
                Invalidate();
                EventHandler handler = CheckedChanged;
                if (handler != null) handler(this, EventArgs.Empty);
            }
        }

        public Color OnColor
        {
            get { return onColor; }
            set { onColor = value; Invalidate(); }
        }

        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

        protected override void OnClick(EventArgs e)
        {
            if (Enabled) Checked = !Checked;
            base.OnClick(e);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if ((e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter) && Enabled)
            {
                Checked = !Checked;
                e.Handled = true;
            }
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
            Rectangle track = new Rectangle(1, 1, Width - 3, Height - 3);
            int radius = track.Height / 2;

            Color fill = !Enabled ? Theme.Surface : isChecked ? Color.FromArgb(46, onColor) : Theme.SurfaceAlt;
            Color stroke = !Enabled ? Theme.Border : isChecked ? onColor : hovered ? Theme.BorderBright : Theme.Border;
            Color thumb = !Enabled ? Theme.Muted : isChecked ? onColor : Theme.Dim;

            using (SolidBrush tb = new SolidBrush(fill))
                Draw.FillRoundRect(g, tb, track, radius);
            using (Pen tp = new Pen(stroke, 1.2f))
                Draw.DrawRoundRect(g, tp, track, radius);

            int knobSize = track.Height - 6;
            int knobX = isChecked ? track.Right - knobSize - 3 : track.Left + 3;
            int knobY = track.Top + 3;
            using (SolidBrush kb = new SolidBrush(thumb))
                g.FillEllipse(kb, knobX, knobY, knobSize, knobSize);
        }
    }

    class PlayCtaButton : Control, IButtonControl
    {
        bool hovered;
        bool pressed;
        bool isDefault;
        DialogResult dialogResult = DialogResult.None;
        string sublabel = "Direct3D 12 Runtime";

        public PlayCtaButton()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
            Cursor = Cursors.Hand;
            Size = new Size(256, 56);
            Font = Scaling.Font("Bahnschrift SemiBold", 13f, FontStyle.Bold);
            TabStop = true;
        }

        public string Sublabel
        {
            get { return sublabel; }
            set { sublabel = value ?? ""; Invalidate(); }
        }

        public DialogResult DialogResult
        {
            get { return dialogResult; }
            set { dialogResult = value; }
        }

        public void NotifyDefault(bool value)
        {
            isDefault = value;
            Invalidate();
        }

        public void PerformClick()
        {
            if (CanSelect && Enabled) OnClick(EventArgs.Empty);
        }

        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; pressed = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { pressed = true; Invalidate(); } base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { pressed = false; Invalidate(); base.OnMouseUp(e); }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if ((e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter) && Enabled)
            {
                PerformClick();
                e.Handled = true;
            }
            base.OnKeyDown(e);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            Color bg = Parent != null ? Parent.BackColor : Theme.Surface;
            using (SolidBrush b = new SolidBrush(bg))
                e.Graphics.FillRectangle(b, ClientRectangle);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);

            if (!Enabled)
            {
                using (SolidBrush disabledBg = new SolidBrush(Theme.Panel))
                    Draw.FillRoundRect(g, disabledBg, rect, 10);
                using (Pen border = new Pen(Theme.Border, 1f))
                    Draw.DrawRoundRect(g, border, rect, 10);
                TextRenderer.DrawText(g, Text, Font, rect, Theme.Muted,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
                return;
            }

            Color c1 = pressed ? Color.FromArgb(220, 48, 112) : hovered ? Color.FromArgb(255, 102, 158) : Theme.Accent;
            Color c2 = pressed ? Color.FromArgb(225, 86, 68) : hovered ? Color.FromArgb(255, 132, 98) : Color.FromArgb(255, 106, 86);

            using (LinearGradientBrush fill = new LinearGradientBrush(rect, c1, c2, 12f))
                Draw.FillRoundRect(g, fill, rect, 10);

            if (isDefault || Focused)
            {
                using (Pen glow = new Pen(Color.FromArgb(140, 255, 220, 236), 1.2f))
                    Draw.DrawRoundRect(g, glow, rect, 10);
            }

            int centerOffset = sublabel.Length > 0 ? -7 : 0;
            Rectangle mainRect = new Rectangle(14, centerOffset, Width - 28, Height);
            TextRenderer.DrawText(g, "\u25B6  " + Text.ToUpperInvariant(), Font, mainRect, Theme.Back,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            if (sublabel.Length > 0)
            {
                Rectangle subRect = new Rectangle(14, Height / 2 + 4, Width - 28, Height / 2 - 8);
                TextRenderer.DrawText(g, sublabel, Theme.Kicker, subRect, Color.FromArgb(220, 18, 12, 22),
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.Top | TextFormatFlags.NoPrefix);
            }
        }
    }

    class SidebarActionButton : Control
    {
        bool hovered;
        bool pressed;
        string glyph = "";
        Color accent = Theme.Cyan;

        public SidebarActionButton()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
            Cursor = Cursors.Hand;
            Font = Scaling.Font("Segoe UI Semibold", 9.8f, FontStyle.Bold);
            TabStop = true;
            Size = new Size(212, 34);
        }

        public string Glyph
        {
            get { return glyph; }
            set { glyph = value ?? ""; Invalidate(); }
        }

        public Color AccentColor
        {
            get { return accent; }
            set { accent = value; Invalidate(); }
        }

        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; pressed = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { pressed = true; Invalidate(); } base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { pressed = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter)
            {
                OnClick(EventArgs.Empty);
                e.Handled = true;
            }
            base.OnKeyDown(e);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            Color bg = Parent != null ? Parent.BackColor : Theme.Surface;
            using (SolidBrush b = new SolidBrush(bg))
                e.Graphics.FillRectangle(b, ClientRectangle);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);

            Color fillTop = pressed ? Color.FromArgb(46, accent) : hovered ? Color.FromArgb(32, accent) : Theme.Panel;
            Color fillBot = pressed ? Theme.Panel : hovered ? Theme.SurfaceAlt : Color.FromArgb(21, 20, 32);
            using (LinearGradientBrush fill = new LinearGradientBrush(rect, fillTop, fillBot, 0f))
                Draw.FillRoundRect(g, fill, rect, 7);

            Color borderCol = hovered || Focused ? Color.FromArgb(165, accent) : Theme.Border;
            using (Pen border = new Pen(borderCol, 1f))
                Draw.DrawRoundRect(g, border, rect, 7);

            if (hovered)
            {
                Rectangle bar = new Rectangle(2, 7, 3, Math.Max(8, Height - 14));
                using (SolidBrush bb = new SolidBrush(accent))
                    Draw.FillRoundRect(g, bb, bar, 2);
            }

            int chipSize = Math.Max(18, Height - 12);
            Rectangle chip = new Rectangle(9, (Height - chipSize) / 2, chipSize, chipSize);
            using (SolidBrush cb = new SolidBrush(Color.FromArgb(hovered ? 56 : 34, accent)))
                Draw.FillRoundRect(g, cb, chip, 5);
            TextRenderer.DrawText(g, glyph, Theme.Small, chip, accent,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            Rectangle textRect = new Rectangle(chip.Right + 9, 0, Math.Max(20, Width - chip.Right - 28), Height);
            TextRenderer.DrawText(g, Text, Font, textRect, hovered ? Theme.Text : Theme.Dim,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            Rectangle chevRect = new Rectangle(Width - 22, 0, 14, Height);
            TextRenderer.DrawText(g, "\u203A", Scaling.Font("Segoe UI", 12f, FontStyle.Bold), chevRect,
                hovered ? accent : Theme.Muted,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }
    }

    class LogoLinkCard : Control
    {
        bool hovered;
        bool pressed;
        Image logo;
        Color accent = Theme.Accent;

        public LogoLinkCard()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
            Cursor = Cursors.Hand;
            TabStop = true;
            Size = new Size(212, 62);
        }

        public Image Logo
        {
            get { return logo; }
            set { logo = value; Invalidate(); }
        }

        public Color AccentColor
        {
            get { return accent; }
            set { accent = value; Invalidate(); }
        }

        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; pressed = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { pressed = true; Invalidate(); } base.OnMouseDown(e); }
        protected override void OnMouseUp(MouseEventArgs e) { pressed = false; Invalidate(); base.OnMouseUp(e); }
        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter)
            {
                OnClick(EventArgs.Empty);
                e.Handled = true;
            }
            base.OnKeyDown(e);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            Color bg = Parent != null ? Parent.BackColor : Theme.Surface;
            using (SolidBrush b = new SolidBrush(bg))
                e.Graphics.FillRectangle(b, ClientRectangle);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);

            Color top = pressed ? Color.FromArgb(52, accent) : hovered ? Color.FromArgb(34, accent) : Theme.Panel;
            Color bot = pressed ? Theme.Panel : hovered ? Theme.SurfaceAlt : Color.FromArgb(20, 19, 30);
            using (LinearGradientBrush fill = new LinearGradientBrush(rect, top, bot, 15f))
                Draw.FillRoundRect(g, fill, rect, 8);

            using (Pen border = new Pen(hovered || Focused ? Color.FromArgb(180, accent) : Theme.Border, 1f))
                Draw.DrawRoundRect(g, border, rect, 8);

            if (logo != null)
            {
                int padX = 16;
                int padY = 8;
                int availW = Math.Max(16, Width - padX * 2);
                int availH = Math.Max(16, Height - padY * 2);
                float ratio = Math.Min((float)availW / logo.Width, (float)availH / logo.Height);
                int dw = Math.Max(1, (int)Math.Round(logo.Width * ratio));
                int dh = Math.Max(1, (int)Math.Round(logo.Height * ratio));
                int dx = (Width - dw) / 2;
                int dy = (Height - dh) / 2;
                g.DrawImage(logo, dx, dy, dw, dh);
            }
            else if (Text.Length > 0)
            {
                TextRenderer.DrawText(g, Text, Theme.Small, rect, Theme.Text,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }
        }
    }

    class NeonProgressBar : Control
    {
        readonly Timer animTimer = new Timer();
        int done;
        int total;
        bool marquee = true;
        float phase;

        public NeonProgressBar()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            Size = new Size(568, 22);
            BackColor = Theme.Panel;
            animTimer.Interval = 30;
            animTimer.Tick += delegate
            {
                phase += 0.032f;
                if (phase > 2.0f) phase -= 2.0f;
                Invalidate();
            };
            animTimer.Start();
        }

        public void SetProgress(int newDone, int newTotal)
        {
            done = newDone;
            total = newTotal;
            marquee = !(newTotal > 0 && newDone >= 0);
            if (!animTimer.Enabled) animTimer.Start();
            Invalidate();
        }

        public void StopAnimation()
        {
            animTimer.Stop();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) animTimer.Dispose();
            base.Dispose(disposing);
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
            int radius = Math.Max(4, Math.Min(10, Height / 2));

            // Dark inset track
            using (SolidBrush trackBrush = new SolidBrush(Theme.Surface))
                Draw.FillRoundRect(g, trackBrush, rect, radius);

            // Subtle HUD tick segments inside track
            using (Pen tickPen = new Pen(Color.FromArgb(40, Theme.BorderBright), 1f))
            {
                for (int tx = 20; tx < Width - 12; tx += 20)
                    g.DrawLine(tickPen, tx, 4, tx, Height - 5);
            }

            Rectangle inner = new Rectangle(2, 2, Math.Max(4, Width - 5), Math.Max(4, Height - 5));
            using (GraphicsPath clip = Draw.RoundRect(inner, Math.Max(3, radius - 2)))
            {
                g.SetClip(clip);
                if (marquee)
                {
                    // Smooth ping-pong neon sweep capsule
                    double t = phase <= 1.0f ? phase : 2.0f - phase;
                    int pulseW = Math.Max(64, (int)(inner.Width * 0.28));
                    int travel = Math.Max(1, inner.Width - pulseW);
                    int px = inner.Left + (int)(t * travel);
                    Rectangle pulse = new Rectangle(px, inner.Top, pulseW, inner.Height);
                    using (LinearGradientBrush pb = new LinearGradientBrush(pulse, Theme.Cyan, Theme.Accent, 0f))
                        Draw.FillRoundRect(g, pb, pulse, Math.Max(3, radius - 2));

                    using (SolidBrush core = new SolidBrush(Color.FromArgb(95, 255, 255, 255)))
                        Draw.FillRoundRect(g, core, new Rectangle(px + pulseW / 4, inner.Top + 2, pulseW / 2, Math.Max(2, inner.Height / 3)), 2);
                }
                else
                {
                    double ratio = Math.Max(0.0, Math.Min(1.0, (double)done / total));
                    int fillW = (int)Math.Round(inner.Width * ratio);
                    if (fillW > 2)
                    {
                        Rectangle fillRect = new Rectangle(inner.Left, inner.Top, fillW, inner.Height);
                        using (LinearGradientBrush fb = new LinearGradientBrush(
                            new Rectangle(inner.Left, inner.Top, Math.Max(8, inner.Width), inner.Height),
                            Theme.Cyan, Theme.Accent, 0f))
                        {
                            Draw.FillRoundRect(g, fb, fillRect, Math.Max(3, radius - 2));
                        }

                        // Moving diagonal sheen highlight across active progress bar
                        int sheenX = inner.Left + (int)((phase % 1.0f) * (fillW + 80)) - 40;
                        Rectangle sheen = new Rectangle(sheenX, inner.Top, 40, inner.Height);
                        using (LinearGradientBrush sb = new LinearGradientBrush(sheen,
                            Color.FromArgb(0, 255, 255, 255), Color.FromArgb(90, 255, 255, 255), 25f))
                        {
                            sb.SetBlendTriangularShape(0.5f);
                            g.FillRectangle(sb, Rectangle.Intersect(sheen, fillRect));
                        }

                        // Bright leading edge flare
                        if (fillW > 6)
                        {
                            Rectangle edge = new Rectangle(fillRect.Right - 4, inner.Top + 1, 3, Math.Max(2, inner.Height - 2));
                            using (SolidBrush eb = new SolidBrush(Color.FromArgb(180, 255, 255, 255)))
                                g.FillRectangle(eb, edge);
                        }
                    }
                }
                g.ResetClip();
            }

            using (Pen border = new Pen(Theme.BorderBright, 1f))
                Draw.DrawRoundRect(g, border, rect, radius);
        }
    }

    enum WindowCaptionKind
    {
        Minimize,
        Maximize,
        Restore,
        Close
    }

    class WindowCaptionButton : Control
    {
        WindowCaptionKind kind;
        bool hovered;
        bool pressed;

        public WindowCaptionButton(WindowCaptionKind kind)
        {
            this.kind = kind;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            Cursor = Cursors.Hand;
            TabStop = false;
            Size = new Size(34, 28);
            BackColor = Theme.Surface;
            UpdateAccessibleName();
        }

        public WindowCaptionKind Kind
        {
            get { return kind; }
            set
            {
                if (kind == value) return;
                kind = value;
                UpdateAccessibleName();
                Invalidate();
            }
        }

        void UpdateAccessibleName()
        {
            switch (kind)
            {
                case WindowCaptionKind.Minimize: AccessibleName = "Minimize window"; break;
                case WindowCaptionKind.Maximize: AccessibleName = "Maximize window"; break;
                case WindowCaptionKind.Restore: AccessibleName = "Restore window"; break;
                case WindowCaptionKind.Close: AccessibleName = "Close window"; break;
            }
        }

        protected override void OnMouseEnter(EventArgs e) { hovered = true; Invalidate(); base.OnMouseEnter(e); }
        protected override void OnMouseLeave(EventArgs e) { hovered = false; pressed = false; Invalidate(); base.OnMouseLeave(e); }
        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left) { pressed = true; Invalidate(); }
            base.OnMouseDown(e);
        }
        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (pressed) { pressed = false; Invalidate(); }
            base.OnMouseUp(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Color bg = Theme.Surface;
            Color border = Theme.Border;
            Color fg = Theme.Dim;

            if (kind == WindowCaptionKind.Close)
            {
                if (pressed) { bg = Color.FromArgb(214, 48, 110); border = Theme.Accent; fg = Theme.Back; }
                else if (hovered) { bg = Theme.Accent; border = Theme.Accent; fg = Theme.Back; }
            }
            else
            {
                if (pressed) { bg = Theme.CyanSoft; border = Theme.Cyan; fg = Theme.Text; }
                else if (hovered) { bg = Theme.SurfaceAlt; border = Theme.Cyan; fg = Theme.Text; }
            }

            Rectangle rect = new Rectangle(0, 0, Math.Max(4, Width - 1), Math.Max(4, Height - 1));
            using (SolidBrush fill = new SolidBrush(bg))
                Draw.FillRoundRect(g, fill, rect, 6);
            using (Pen bp = new Pen(border, 1f))
                Draw.DrawRoundRect(g, bp, rect, 6);

            float cx = Width / 2f;
            float cy = Height / 2f;
            using (Pen glyph = new Pen(fg, 1.75f))
            {
                glyph.StartCap = LineCap.Round;
                glyph.EndCap = LineCap.Round;
                glyph.LineJoin = LineJoin.Round;
                if (kind == WindowCaptionKind.Minimize)
                {
                    g.DrawLine(glyph, cx - 5f, cy + 2f, cx + 5f, cy + 2f);
                }
                else if (kind == WindowCaptionKind.Maximize)
                {
                    g.DrawRectangle(glyph, cx - 5f, cy - 4.5f, 10f, 9f);
                }
                else if (kind == WindowCaptionKind.Restore)
                {
                    g.DrawLine(glyph, cx - 2.5f, cy - 4.5f, cx + 5f, cy - 4.5f);
                    g.DrawLine(glyph, cx + 5f, cy - 4.5f, cx + 5f, cy + 2.5f);
                    g.DrawLine(glyph, cx + 5f, cy + 2.5f, cx + 3f, cy + 2.5f);
                    g.DrawLine(glyph, cx - 2.5f, cy - 4.5f, cx - 2.5f, cy - 2.5f);
                    g.DrawRectangle(glyph, cx - 5f, cy - 2f, 8f, 7f);
                }
                else
                {
                    g.DrawLine(glyph, cx - 4.5f, cy - 4.5f, cx + 4.5f, cy + 4.5f);
                    g.DrawLine(glyph, cx + 4.5f, cy - 4.5f, cx - 4.5f, cy + 4.5f);
                }
            }
        }
    }

    static class WindowChrome
    {
        public static void EnableDrag(Form form, bool allowDoubleClickMaximize, params Control[] handles)
        {
            MouseEventHandler onMouseDown = delegate(object sender, MouseEventArgs e)
            {
                if (e.Button != MouseButtons.Left) return;
                if (allowDoubleClickMaximize && e.Clicks >= 2)
                {
                    form.WindowState = form.WindowState == FormWindowState.Maximized
                        ? FormWindowState.Normal
                        : FormWindowState.Maximized;
                    return;
                }
                if (e.Clicks == 1 && form.IsHandleCreated)
                {
                    Native.ReleaseCapture();
                    Native.SendMessage(form.Handle, 0xA1, 0x2, 0);
                }
            };
            foreach (Control handle in handles)
                if (handle != null) handle.MouseDown += onMouseDown;
        }

        public static void PaintFrameBorder(Form form, Color borderColor)
        {
            form.Paint += delegate(object sender, PaintEventArgs e)
            {
                if (form.ClientSize.Width <= 2 || form.ClientSize.Height <= 2) return;
                Rectangle bar = new Rectangle(0, 0, form.ClientSize.Width, 2);
                using (LinearGradientBrush accent = new LinearGradientBrush(
                    bar, Theme.Cyan, Theme.Accent, 0f))
                    e.Graphics.FillRectangle(accent, bar);
                if (form.WindowState != FormWindowState.Maximized)
                {
                    using (Pen pen = new Pen(borderColor, 1f))
                        e.Graphics.DrawRectangle(pen, 0, 0, form.ClientSize.Width - 1, form.ClientSize.Height - 1);
                }
            };
        }

        public static void AttachDialogChrome(Form form, bool allowMinimize, Action onClose)
        {
            form.FormBorderStyle = FormBorderStyle.None;
            form.MaximizeBox = false;
            form.MinimizeBox = allowMinimize;
            form.ControlBox = false;

            const int margin = 12;
            const int gap = 6;
            WindowCaptionButton close = new WindowCaptionButton(WindowCaptionKind.Close)
            {
                Location = new Point(Math.Max(margin, form.ClientSize.Width - margin - 34), 10),
                Anchor = AnchorStyles.Top | AnchorStyles.Right
            };
            close.Click += delegate
            {
                if (onClose != null) onClose();
                else form.Close();
            };
            form.Controls.Add(close);
            close.BringToFront();

            if (allowMinimize)
            {
                WindowCaptionButton min = new WindowCaptionButton(WindowCaptionKind.Minimize)
                {
                    Location = new Point(Math.Max(margin, close.Left - gap - 34), 10),
                    Anchor = AnchorStyles.Top | AnchorStyles.Right
                };
                min.Click += delegate { form.WindowState = FormWindowState.Minimized; };
                form.Controls.Add(min);
                min.BringToFront();
            }

            EnableDrag(form, false, form);
            PaintFrameBorder(form, Theme.BorderBright);
            UiMotion.AttachEntrance(form, 115, 8);
        }

        public static void ForceFullRepaint(Form form)
        {
            if (form == null || form.IsDisposed || !form.IsHandleCreated) return;
            form.PerformLayout();
            form.Invalidate(true);
            form.Update();
            Native.RedrawWindow(form.Handle, IntPtr.Zero, IntPtr.Zero, 0x0585u);
        }
    }

    static class UiMotion
    {
        public static double EaseOutCubic(double t)
        {
            double inv = 1.0 - Math.Max(0.0, Math.Min(1.0, t));
            return 1.0 - inv * inv * inv;
        }

        public static void AttachEntrance(Form form, int durationMs, int slidePx)
        {
            form.Opacity = 0.0;
            System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 15 };
            Stopwatch clock = new Stopwatch();
            int targetTop = 0;
            bool sliding = false;

            form.Shown += delegate
            {
                if (form.IsDisposed) return;
                targetTop = form.Top;
                sliding = slidePx > 0 && form.WindowState == FormWindowState.Normal;
                if (sliding) form.Top = targetTop + slidePx;
                clock.Reset();
                clock.Start();
                timer.Start();
            };

            timer.Tick += delegate
            {
                if (form.IsDisposed) { timer.Stop(); timer.Dispose(); return; }
                double t = durationMs <= 0 ? 1.0 : Math.Min(1.0, clock.Elapsed.TotalMilliseconds / durationMs);
                double e = EaseOutCubic(t);
                form.Opacity = e;
                if (sliding && form.WindowState == FormWindowState.Normal)
                {
                    int nextTop = targetTop + (int)Math.Round(slidePx * (1.0 - e));
                    if (form.Top != nextTop) form.Top = nextTop;
                }
                if (t >= 1.0)
                {
                    timer.Stop();
                    form.Opacity = 1.0;
                    if (sliding && form.WindowState == FormWindowState.Normal) form.Top = targetTop;
                }
            };

            form.FormClosing += delegate
            {
                timer.Stop();
                if (sliding && form.WindowState == FormWindowState.Normal) form.Top = targetTop;
                form.Opacity = 1.0;
            };
            form.Disposed += delegate { timer.Dispose(); };
        }
    }
}
