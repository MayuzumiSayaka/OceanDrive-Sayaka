// Interactive Controls page with Controller (XInput live tester & vibration) and Keyboard & Mouse tester + bindings.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace OceanDrive
{
    static class XInputNative
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct XINPUT_GAMEPAD
        {
            public ushort wButtons;
            public byte bLeftTrigger;
            public byte bRightTrigger;
            public short sThumbLX;
            public short sThumbLY;
            public short sThumbRX;
            public short sThumbRY;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct XINPUT_STATE
        {
            public uint dwPacketNumber;
            public XINPUT_GAMEPAD Gamepad;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct XINPUT_VIBRATION
        {
            public ushort wLeftMotorSpeed;
            public ushort wRightMotorSpeed;
        }

        [DllImport("xinput1_4.dll", EntryPoint = "XInputGetState")]
        static extern int GetState14(int dwUserIndex, ref XINPUT_STATE pState);

        [DllImport("xinput1_4.dll", EntryPoint = "XInputSetState")]
        static extern int SetState14(int dwUserIndex, ref XINPUT_VIBRATION pVibration);

        public const ushort DPAD_UP = 0x0001;
        public const ushort DPAD_DOWN = 0x0002;
        public const ushort DPAD_LEFT = 0x0004;
        public const ushort DPAD_RIGHT = 0x0008;
        public const ushort START = 0x0010;
        public const ushort BACK = 0x0020;
        public const ushort LEFT_THUMB = 0x0040;
        public const ushort RIGHT_THUMB = 0x0080;
        public const ushort LEFT_SHOULDER = 0x0100;
        public const ushort RIGHT_SHOULDER = 0x0200;
        public const ushort A = 0x1000;
        public const ushort B = 0x2000;
        public const ushort X = 0x4000;
        public const ushort Y = 0x8000;

        public static bool TryGetState(int slot, out XINPUT_STATE state)
        {
            state = new XINPUT_STATE();
            try
            {
                return GetState14(slot, ref state) == 0;
            }
            catch (DllNotFoundException)
            {
                return false;
            }
            catch (EntryPointNotFoundException)
            {
                return false;
            }
        }

        public static void TryVibrate(int slot, ushort left, ushort right)
        {
            try
            {
                XINPUT_VIBRATION vib = new XINPUT_VIBRATION
                {
                    wLeftMotorSpeed = left,
                    wRightMotorSpeed = right
                };
                SetState14(slot, ref vib);
            }
            catch (DllNotFoundException) { }
            catch (EntryPointNotFoundException) { }
        }
    }

    class GamepadVisual : Control
    {
        bool connected;
        XInputNative.XINPUT_GAMEPAD pad;

        public GamepadVisual()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            BackColor = Theme.Panel;
        }

        public void UpdateState(bool isConnected, XInputNative.XINPUT_GAMEPAD state)
        {
            connected = isConnected;
            pad = state;
            Invalidate();
        }

        static bool Has(ushort buttons, ushort mask)
        {
            return (buttons & mask) != 0;
        }

        static float NormThumb(short raw)
        {
            return raw < 0 ? raw / 32768f : raw / 32767f;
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
            int w = Width;
            int h = Height;

            // Main controller housing silhouette
            Rectangle body = new Rectangle(34, 92, w - 68, h - 134);
            using (SolidBrush bodyBrush = new SolidBrush(Theme.Surface))
                Draw.FillRoundRect(g, bodyBrush, body, 36);
            using (Pen bodyPen = new Pen(connected ? Theme.BorderBright : Theme.Border, 1.4f))
                Draw.DrawRoundRect(g, bodyPen, body, 36);

            ushort btn = connected ? pad.wButtons : (ushort)0;

            // Analog triggers LT / RT
            DrawTriggerBar(g, new Rectangle(52, 12, 166, 30), "LT", connected ? pad.bLeftTrigger : (byte)0, Theme.Cyan);
            DrawTriggerBar(g, new Rectangle(w - 218, 12, 166, 30), "RT", connected ? pad.bRightTrigger : (byte)0, Theme.Accent);

            // Bumpers LB / RB
            DrawPillButton(g, new Rectangle(52, 50, 146, 28), "LB", Has(btn, XInputNative.LEFT_SHOULDER), Theme.Cyan);
            DrawPillButton(g, new Rectangle(w - 198, 50, 146, 28), "RB", Has(btn, XInputNative.RIGHT_SHOULDER), Theme.Cyan);

            // Center Back / Guide / Start
            int mid = w / 2;
            DrawPillButton(g, new Rectangle(mid - 98, 152, 56, 26), "VIEW", Has(btn, XInputNative.BACK), Theme.Gold);
            DrawPillButton(g, new Rectangle(mid + 42, 152, 56, 26), "MENU", Has(btn, XInputNative.START), Theme.Gold);

            // Center status ring
            Rectangle guide = new Rectangle(mid - 18, 144, 36, 36);
            using (SolidBrush gb = new SolidBrush(connected ? Color.FromArgb(40, Theme.Cyan) : Theme.Panel))
                g.FillEllipse(gb, guide);
            using (Pen gp = new Pen(connected ? Theme.Cyan : Theme.Border, 1.5f))
                g.DrawEllipse(gp, guide);
            TextRenderer.DrawText(g, "OD", Theme.Kicker, guide, connected ? Theme.Cyan : Theme.Muted,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            // Left Stick (upper-left)
            float lx = connected ? NormThumb(pad.sThumbLX) : 0f;
            float ly = connected ? NormThumb(pad.sThumbLY) : 0f;
            DrawThumbStick(g, new Point(126, 174), 46, lx, ly, Has(btn, XInputNative.LEFT_THUMB), "L3", Theme.Cyan);

            // D-Pad (lower-left)
            DrawDpad(g, new Point(196, 288), btn);

            // Right Stick (lower-right)
            float rx = connected ? NormThumb(pad.sThumbRX) : 0f;
            float ry = connected ? NormThumb(pad.sThumbRY) : 0f;
            DrawThumbStick(g, new Point(w - 196, 288), 46, rx, ry, Has(btn, XInputNative.RIGHT_THUMB), "R3", Theme.Accent);

            // ABXY buttons (upper-right diamond)
            Point abxy = new Point(w - 126, 174);
            DrawFaceButton(g, new Point(abxy.X, abxy.Y - 34), "Y", Has(btn, XInputNative.Y), Theme.Gold);
            DrawFaceButton(g, new Point(abxy.X - 34, abxy.Y), "X", Has(btn, XInputNative.X), Theme.Cyan);
            DrawFaceButton(g, new Point(abxy.X + 34, abxy.Y), "B", Has(btn, XInputNative.B), Theme.Accent);
            DrawFaceButton(g, new Point(abxy.X, abxy.Y + 34), "A", Has(btn, XInputNative.A), Theme.Good);

            // Bottom telemetry footer
            Rectangle telRect = new Rectangle(34, h - 34, w - 68, 24);
            string tel = connected
                ? string.Format("Left Stick ({0:+0.00;-0.00;0.00}, {1:+0.00;-0.00;0.00})   \u2022   Right Stick ({2:+0.00;-0.00;0.00}, {3:+0.00;-0.00;0.00})", lx, ly, rx, ry)
                : "No XInput controller detected on this slot. Connect via USB / Bluetooth and press any button.";
            TextRenderer.DrawText(g, tel, Theme.Small, telRect, connected ? Theme.Dim : Theme.Muted,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        void DrawTriggerBar(Graphics g, Rectangle rect, string label, byte value, Color color)
        {
            using (SolidBrush bg = new SolidBrush(Theme.Surface))
                Draw.FillRoundRect(g, bg, rect, 6);
            int pct = value * 100 / 255;
            if (value > 0)
            {
                int fillW = Math.Max(6, (rect.Width - 4) * value / 255);
                Rectangle fillRect = new Rectangle(rect.Left + 2, rect.Top + 2, fillW, rect.Height - 4);
                using (SolidBrush fb = new SolidBrush(Color.FromArgb(170, color)))
                    Draw.FillRoundRect(g, fb, fillRect, 4);
            }
            using (Pen bp = new Pen(value > 10 ? color : Theme.Border, 1f))
                Draw.DrawRoundRect(g, bp, rect, 6);
            TextRenderer.DrawText(g, label + ": " + pct + "%", Theme.Small, rect, value > 20 ? Theme.Text : Theme.Dim,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }

        void DrawPillButton(Graphics g, Rectangle rect, string label, bool active, Color color)
        {
            using (SolidBrush bg = new SolidBrush(active ? Color.FromArgb(180, color) : Theme.Panel))
                Draw.FillRoundRect(g, bg, rect, 6);
            using (Pen bp = new Pen(active ? color : Theme.BorderBright, 1f))
                Draw.DrawRoundRect(g, bp, rect, 6);
            TextRenderer.DrawText(g, label, Theme.Small, rect, active ? Theme.Back : Theme.Text,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }

        void DrawThumbStick(Graphics g, Point center, int radius, float nx, float ny, bool clicked, string tag, Color color)
        {
            Rectangle outer = new Rectangle(center.X - radius, center.Y - radius, radius * 2, radius * 2);
            using (SolidBrush ob = new SolidBrush(Theme.Panel))
                g.FillEllipse(ob, outer);
            using (Pen op = new Pen(clicked ? color : Theme.BorderBright, clicked ? 2f : 1.2f))
                g.DrawEllipse(op, outer);

            // Deadzone ring (~24%)
            int dz = (int)(radius * 0.24f);
            Rectangle dzRect = new Rectangle(center.X - dz, center.Y - dz, dz * 2, dz * 2);
            using (Pen dp = new Pen(Theme.Border, 1f))
            {
                dp.DashStyle = DashStyle.Dot;
                g.DrawEllipse(dp, dzRect);
            }

            // Crosshair
            using (Pen cp = new Pen(Theme.Border, 1f))
            {
                g.DrawLine(cp, center.X - radius + 6, center.Y, center.X + radius - 6, center.Y);
                g.DrawLine(cp, center.X, center.Y - radius + 6, center.X, center.Y + radius - 6);
            }

            // Live stick knob (note XInput +Y is up -> invert screen Y)
            int travel = radius - 13;
            int kx = center.X + (int)(nx * travel);
            int ky = center.Y - (int)(ny * travel);
            Rectangle knob = new Rectangle(kx - 11, ky - 11, 22, 22);
            bool moved = Math.Abs(nx) > 0.15f || Math.Abs(ny) > 0.15f || clicked;
            using (SolidBrush kb = new SolidBrush(clicked ? color : moved ? Color.FromArgb(200, color) : Theme.SurfaceAlt))
                g.FillEllipse(kb, knob);
            using (Pen kp = new Pen(moved ? color : Theme.Dim, 1.2f))
                g.DrawEllipse(kp, knob);

            TextRenderer.DrawText(g, tag, Theme.Kicker, new Rectangle(center.X - 20, center.Y + radius + 4, 40, 18),
                clicked ? color : Theme.Dim, TextFormatFlags.HorizontalCenter | TextFormatFlags.Top | TextFormatFlags.NoPrefix);
        }

        void DrawDpad(Graphics g, Point center, ushort buttons)
        {
            int arm = 24;
            DrawDpadArm(g, new Rectangle(center.X - arm / 2, center.Y - arm - arm / 2, arm, arm), "\u25B2", Has(buttons, XInputNative.DPAD_UP));
            DrawDpadArm(g, new Rectangle(center.X - arm / 2, center.Y + arm / 2, arm, arm), "\u25BC", Has(buttons, XInputNative.DPAD_DOWN));
            DrawDpadArm(g, new Rectangle(center.X - arm - arm / 2, center.Y - arm / 2, arm, arm), "\u25C4", Has(buttons, XInputNative.DPAD_LEFT));
            DrawDpadArm(g, new Rectangle(center.X + arm / 2, center.Y - arm / 2, arm, arm), "\u25BA", Has(buttons, XInputNative.DPAD_RIGHT));

            Rectangle mid = new Rectangle(center.X - arm / 2, center.Y - arm / 2, arm, arm);
            using (SolidBrush mb = new SolidBrush(Theme.Panel))
                g.FillRectangle(mb, mid);
        }

        void DrawDpadArm(Graphics g, Rectangle rect, string arrow, bool active)
        {
            using (SolidBrush b = new SolidBrush(active ? Theme.Cyan : Theme.Panel))
                Draw.FillRoundRect(g, b, rect, 4);
            using (Pen p = new Pen(active ? Theme.Cyan : Theme.BorderBright, 1f))
                Draw.DrawRoundRect(g, p, rect, 4);
            TextRenderer.DrawText(g, arrow, Theme.Small, rect, active ? Theme.Back : Theme.Dim,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }

        void DrawFaceButton(Graphics g, Point center, string letter, bool active, Color color)
        {
            Rectangle r = new Rectangle(center.X - 15, center.Y - 15, 30, 30);
            using (SolidBrush b = new SolidBrush(active ? color : Theme.Panel))
                g.FillEllipse(b, r);
            using (Pen p = new Pen(color, active ? 2f : 1.3f))
                g.DrawEllipse(p, r);
            TextRenderer.DrawText(g, letter, Scaling.Font("Segoe UI", 10f, FontStyle.Bold), r, active ? Theme.Back : color,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }
    }

    class KeyMouseTestPad : Control
    {
        readonly HashSet<Keys> heldKeys = new HashSet<Keys>();
        readonly List<string> history = new List<string>();
        bool leftBtn, rightBtn, midBtn, x1Btn, x2Btn;
        string lastInput = "Click inside this box, then press keys or mouse buttons";
        string wheelNote = "";

        public KeyMouseTestPad()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
            TabStop = true;
            Cursor = Cursors.Hand;
            BackColor = Theme.Panel;
        }

        protected override bool IsInputKey(Keys keyData) { return true; }

        void Record(string item)
        {
            lastInput = item;
            history.Insert(0, item);
            if (history.Count > 10) history.RemoveAt(history.Count - 1);
        }

        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e)
        {
            heldKeys.Clear();
            leftBtn = rightBtn = midBtn = x1Btn = x2Btn = false;
            Invalidate();
            base.OnLostFocus(e);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            heldKeys.Add(e.KeyCode);
            Record(string.Format("Key: {0}  (0x{1:X2})", e.KeyCode, (int)e.KeyCode));
            e.Handled = true;
            e.SuppressKeyPress = true;
            Invalidate();
            base.OnKeyDown(e);
        }

        protected override void OnKeyUp(KeyEventArgs e)
        {
            heldKeys.Remove(e.KeyCode);
            e.Handled = true;
            Invalidate();
            base.OnKeyUp(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            Focus();
            if (e.Button == MouseButtons.Left) { leftBtn = true; Record("Mouse: Left Click"); }
            else if (e.Button == MouseButtons.Right) { rightBtn = true; Record("Mouse: Right Click"); }
            else if (e.Button == MouseButtons.Middle) { midBtn = true; Record("Mouse: Middle Click"); }
            else if (e.Button == MouseButtons.XButton1) { x1Btn = true; Record("Mouse: Side Back (X1)"); }
            else if (e.Button == MouseButtons.XButton2) { x2Btn = true; Record("Mouse: Side Forward (X2)"); }
            Invalidate();
            base.OnMouseDown(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left) leftBtn = false;
            else if (e.Button == MouseButtons.Right) rightBtn = false;
            else if (e.Button == MouseButtons.Middle) midBtn = false;
            else if (e.Button == MouseButtons.XButton1) x1Btn = false;
            else if (e.Button == MouseButtons.XButton2) x2Btn = false;
            Invalidate();
            base.OnMouseUp(e);
        }

        protected override void OnMouseWheel(MouseEventArgs e)
        {
            wheelNote = e.Delta > 0 ? "Wheel Up" : "Wheel Down";
            Record("Mouse: " + wheelNote);
            Invalidate();
            base.OnMouseWheel(e);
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

            using (SolidBrush fill = new SolidBrush(Theme.Surface))
                Draw.FillRoundRect(g, fill, rect, 10);
            using (Pen border = new Pen(Focused ? Theme.Cyan : Theme.BorderBright, Focused ? 1.5f : 1f))
                Draw.DrawRoundRect(g, border, rect, 10);

            string focusLabel = Focused ? "LISTENING FOR KEYBOARD & MOUSE INPUT" : "CLICK HERE TO START INPUT TEST";
            TextRenderer.DrawText(g, focusLabel, Theme.Kicker, new Rectangle(18, 14, Width - 36, 20),
                Focused ? Theme.Good : Theme.Gold, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            // Last detected input hero box
            Rectangle heroBox = new Rectangle(18, 42, Width - 36, 48);
            using (SolidBrush hb = new SolidBrush(Theme.Panel))
                Draw.FillRoundRect(g, hb, heroBox, 8);
            using (Pen hp = new Pen(Theme.Border, 1f))
                Draw.DrawRoundRect(g, hp, heroBox, 8);
            TextRenderer.DrawText(g, lastInput, Scaling.Font("Segoe UI Semibold", 11.5f, FontStyle.Bold), heroBox, Theme.Text,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Common movement & action keys cluster (left side)
            DrawKeyCap(g, new Rectangle(24, 114, 54, 42), "ESC", heldKeys.Contains(Keys.Escape));
            DrawKeyCap(g, new Rectangle(24, 166, 54, 42), "TAB", heldKeys.Contains(Keys.Tab));
            DrawKeyCap(g, new Rectangle(92, 166, 54, 42), "Q", heldKeys.Contains(Keys.Q));
            DrawKeyCap(g, new Rectangle(152, 166, 54, 42), "W", heldKeys.Contains(Keys.W));
            DrawKeyCap(g, new Rectangle(212, 166, 54, 42), "E", heldKeys.Contains(Keys.E));
            DrawKeyCap(g, new Rectangle(272, 166, 54, 42), "R", heldKeys.Contains(Keys.R));

            DrawKeyCap(g, new Rectangle(24, 216, 60, 42), "CTRL", heldKeys.Contains(Keys.ControlKey) || heldKeys.Contains(Keys.LControlKey));
            DrawKeyCap(g, new Rectangle(92, 216, 54, 42), "A", heldKeys.Contains(Keys.A));
            DrawKeyCap(g, new Rectangle(152, 216, 54, 42), "S", heldKeys.Contains(Keys.S));
            DrawKeyCap(g, new Rectangle(212, 216, 54, 42), "D", heldKeys.Contains(Keys.D));
            DrawKeyCap(g, new Rectangle(272, 216, 54, 42), "F", heldKeys.Contains(Keys.F));

            DrawKeyCap(g, new Rectangle(24, 266, 86, 42), "SHIFT", heldKeys.Contains(Keys.ShiftKey) || heldKeys.Contains(Keys.LShiftKey));
            DrawKeyCap(g, new Rectangle(118, 266, 208, 42), "SPACE", heldKeys.Contains(Keys.Space));

            // Mouse button tester (right side)
            int mx = 348;
            DrawMouseTile(g, new Rectangle(mx, 114, 68, 56), "LMB", leftBtn, Theme.Cyan);
            DrawMouseTile(g, new Rectangle(mx + 74, 114, 68, 56), "RMB", rightBtn, Theme.Accent);
            DrawMouseTile(g, new Rectangle(mx, 178, 142, 38), "MIDDLE / WHEEL", midBtn, Theme.Gold);
            DrawMouseTile(g, new Rectangle(mx, 224, 68, 38), "X1", x1Btn, Theme.Good);
            DrawMouseTile(g, new Rectangle(mx + 74, 224, 68, 38), "X2", x2Btn, Theme.Good);
            if (wheelNote.Length > 0)
            {
                TextRenderer.DrawText(g, wheelNote, Theme.Small, new Rectangle(mx, 270, 142, 24), Theme.Gold,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }

            // Recent event feed
            TextRenderer.DrawText(g, "RECENT INPUT EVENTS", Theme.Kicker, new Rectangle(24, 326, Width - 48, 18), Theme.Muted,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            int hy = 348;
            for (int i = 0; i < Math.Min(5, history.Count); i++)
            {
                TextRenderer.DrawText(g, "\u2022  " + history[i], Theme.Small, new Rectangle(26, hy, Width - 52, 20),
                    i == 0 ? Theme.Cyan : Theme.Dim, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                hy += 22;
            }
        }

        void DrawKeyCap(Graphics g, Rectangle rect, string label, bool active)
        {
            using (SolidBrush b = new SolidBrush(active ? Theme.Cyan : Theme.Panel))
                Draw.FillRoundRect(g, b, rect, 6);
            using (Pen p = new Pen(active ? Theme.Cyan : Theme.BorderBright, 1f))
                Draw.DrawRoundRect(g, p, rect, 6);
            TextRenderer.DrawText(g, label, Theme.Small, rect, active ? Theme.Back : Theme.Text,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }

        void DrawMouseTile(Graphics g, Rectangle rect, string label, bool active, Color color)
        {
            using (SolidBrush b = new SolidBrush(active ? color : Theme.Panel))
                Draw.FillRoundRect(g, b, rect, 6);
            using (Pen p = new Pen(active ? color : Theme.BorderBright, 1f))
                Draw.DrawRoundRect(g, p, rect, 6);
            TextRenderer.DrawText(g, label, Theme.Small, rect, active ? Theme.Back : Theme.Text,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }
    }

    class ControlsPage
    {
        readonly Form owner;
        readonly List<NavButton> tabs = new List<NavButton>();
        readonly Panel[] subPages = new Panel[2];
        readonly NavButton[] slotButtons = new NavButton[4];

        // Controller widgets
        readonly GamepadVisual gamepadVisual;
        readonly PillBadge controllerStatus;
        readonly Label activeInputsLabel;
        readonly Button vibrateButton;
        readonly System.Windows.Forms.Timer pollTimer = new System.Windows.Forms.Timer();
        readonly System.Windows.Forms.Timer vibTimer = new System.Windows.Forms.Timer();

        // KBM widgets
        readonly PillBadge mouseLookBadge;
        readonly PillBadge invertYBadge;

        int activeSlot;
        bool pageActive;
        bool vibrating;

        public ControlsPage(Form owner, Panel page)
        {
            this.owner = owner;

            // ---- Top Submenu Bar ----
            NavButton tabController = new NavButton
            {
                Text = "Controller",
                Glyph = "\u25CE",
                Location = new Point(0, 2),
                Size = new Size(176, 36),
                AccessibleName = "Controller tester"
            };
            tabController.Click += delegate { SelectSubmenu(0); };
            tabs.Add(tabController);
            page.Controls.Add(tabController);

            NavButton tabKbm = new NavButton
            {
                Text = "Keyboard & Mouse",
                Glyph = "\u2328",
                Location = new Point(184, 2),
                Size = new Size(192, 36),
                AccessibleName = "Keyboard and Mouse tester"
            };
            tabKbm.Click += delegate { SelectSubmenu(1); };
            tabs.Add(tabKbm);
            page.Controls.Add(tabKbm);

            // ---- Submenu 0: Controller ----
            Panel controllerPanel = new Panel
            {
                Location = new Point(0, 50),
                Size = new Size(880, 536),
                BackColor = Theme.Back,
                Visible = true
            };
            subPages[0] = controllerPanel;

            GamingCard padCard = new GamingCard
            {
                Location = Point.Empty,
                Size = new Size(540, 536),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };
            Label padHead = Theme.Label("LIVE CONTROLLER TESTER (XINPUT)", Theme.Kicker, Theme.Cyan);
            padHead.Location = new Point(20, 16);
            padCard.Controls.Add(padHead);

            gamepadVisual = new GamepadVisual
            {
                Location = new Point(14, 42),
                Size = new Size(512, 480)
            };
            padCard.Controls.Add(gamepadVisual);
            controllerPanel.Controls.Add(padCard);

            GamingCard padSide = new GamingCard
            {
                Location = new Point(554, 0),
                Size = new Size(326, 536),
                AccentStripe = Theme.Accent,
                TopStripe = true
            };
            Label sideHead = Theme.Label("CONTROLLER DIAGNOSTICS", Theme.Kicker, Theme.Accent);
            sideHead.Location = new Point(20, 16);
            padSide.Controls.Add(sideHead);

            controllerStatus = new PillBadge { Location = new Point(20, 44), Size = new Size(286, 54) };
            padSide.Controls.Add(controllerStatus);

            Label slotHeader = Theme.Label("ACTIVE SLOT", Theme.Kicker, Theme.Muted);
            slotHeader.Location = new Point(20, 114);
            padSide.Controls.Add(slotHeader);

            for (int i = 0; i < 4; i++)
            {
                int slotIdx = i;
                NavButton sb = new NavButton
                {
                    Text = "P" + (i + 1),
                    Location = new Point(20 + i * 73, 138),
                    Size = new Size(67, 34),
                    Selected = i == 0,
                    AccessibleName = "Controller slot " + (i + 1)
                };
                sb.Click += delegate { SelectSlot(slotIdx); };
                slotButtons[i] = sb;
                padSide.Controls.Add(sb);
            }

            vibrateButton = Theme.Button("Test Vibration", true);
            vibrateButton.Location = new Point(20, 190);
            vibrateButton.Size = new Size(286, 40);
            vibrateButton.Click += delegate { TriggerVibration(); };
            padSide.Controls.Add(vibrateButton);

            Label activeHead = Theme.Label("PRESSED INPUTS", Theme.Kicker, Theme.Muted);
            activeHead.Location = new Point(20, 250);
            padSide.Controls.Add(activeHead);

            activeInputsLabel = new Label
            {
                Location = new Point(20, 274),
                Size = new Size(286, 150),
                Font = Theme.Body,
                ForeColor = Theme.Text,
                BackColor = Theme.Panel,
                Text = "Waiting for controller input..."
            };
            padSide.Controls.Add(activeInputsLabel);

            Panel padRule = new Panel { BackColor = Theme.Border, Location = new Point(20, 444), Size = new Size(286, 1) };
            padSide.Controls.Add(padRule);

            Label padNote = new Label
            {
                Location = new Point(20, 456),
                Size = new Size(286, 66),
                Font = Theme.Small,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel,
                Text = "Supports Xbox (XInput) & DualSense / DualShock 4.\r\nSet Input to Controller under Graphics & system \u2192 Controls & HUD."
            };
            padSide.Controls.Add(padNote);
            controllerPanel.Controls.Add(padSide);
            page.Controls.Add(controllerPanel);

            // ---- Submenu 1: Keyboard & Mouse ----
            Panel kbmPanel = new Panel
            {
                Location = new Point(0, 50),
                Size = new Size(880, 536),
                BackColor = Theme.Back,
                Visible = false
            };
            subPages[1] = kbmPanel;

            GamingCard kbmCard = new GamingCard
            {
                Location = Point.Empty,
                Size = new Size(540, 536),
                AccentStripe = Theme.Accent,
                TopStripe = true
            };
            Label kbmHead = Theme.Label("LIVE KEYBOARD & MOUSE TESTER", Theme.Kicker, Theme.Accent);
            kbmHead.Location = new Point(20, 16);
            kbmCard.Controls.Add(kbmHead);

            KeyMouseTestPad testPad = new KeyMouseTestPad
            {
                Location = new Point(16, 44),
                Size = new Size(508, 474)
            };
            kbmCard.Controls.Add(testPad);
            kbmPanel.Controls.Add(kbmCard);

            GamingCard kbmSide = new GamingCard
            {
                Location = new Point(554, 0),
                Size = new Size(326, 536),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };
            Label kbmSideHead = Theme.Label("KEYBINDINGS & MOUSE LOOK", Theme.Kicker, Theme.Cyan);
            kbmSideHead.Location = new Point(20, 16);
            kbmSide.Controls.Add(kbmSideHead);

            mouseLookBadge = new PillBadge { Location = new Point(20, 46), Size = new Size(286, 54) };
            kbmSide.Controls.Add(mouseLookBadge);

            invertYBadge = new PillBadge { Location = new Point(20, 112), Size = new Size(286, 54) };
            kbmSide.Controls.Add(invertYBadge);

            Button editBindings = Theme.Button("Edit Keybindings & Mouse", true);
            editBindings.Location = new Point(20, 186);
            editBindings.Size = new Size(286, 42);
            editBindings.Click += delegate
            {
                using (ControlsForm form = new ControlsForm(false))
                    form.ShowDialog(this.owner);
                RefreshKbmSummary();
            };
            kbmSide.Controls.Add(editBindings);

            Label kbmHelp = new Label
            {
                Location = new Point(20, 248),
                Size = new Size(286, 170),
                Font = Theme.Body,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel,
                Text =
                    "Ocean Drive maps walking, driving, and flying controls automatically from your saved bindings.\r\n\r\n" +
                    "Click \"Edit Keybindings & Mouse\" above to rebind any game action, toggle raw mouse look, invert Y-axis, or adjust sensitivity."
            };
            kbmSide.Controls.Add(kbmHelp);
            kbmPanel.Controls.Add(kbmSide);
            page.Controls.Add(kbmPanel);

            page.AutoScrollMinSize = new Size(0, controllerPanel.Bottom + 12);

            pollTimer.Interval = 33;
            pollTimer.Tick += delegate { PollController(); };

            vibTimer.Interval = 350;
            vibTimer.Tick += delegate { StopVibration(); };

            RefreshKbmSummary();
            SelectSubmenu(0);
        }

        public void SetActive(bool active)
        {
            pageActive = active;
            UpdatePolling();
            if (!active) StopVibration();
        }

        public void StopPolling()
        {
            pageActive = false;
            pollTimer.Stop();
            StopVibration();
        }

        void SelectSubmenu(int index)
        {
            for (int i = 0; i < 2; i++)
            {
                tabs[i].Selected = i == index;
                subPages[i].Visible = i == index;
            }
            if (index == 1) RefreshKbmSummary();
            UpdatePolling();
        }

        void SelectSlot(int slot)
        {
            StopVibration();
            activeSlot = slot;
            for (int i = 0; i < 4; i++) slotButtons[i].Selected = i == slot;
            PollController();
        }

        void UpdatePolling()
        {
            if (pageActive && subPages[0].Visible)
            {
                PollController();
                pollTimer.Start();
            }
            else
            {
                pollTimer.Stop();
            }
        }

        void TriggerVibration()
        {
            XInputNative.XINPUT_STATE state;
            if (!XInputNative.TryGetState(activeSlot, out state))
            {
                activeInputsLabel.Text = "Connect a controller on Player " + (activeSlot + 1) + " to test vibration.";
                return;
            }
            vibrating = true;
            XInputNative.TryVibrate(activeSlot, 38000, 48000);
            vibTimer.Stop();
            vibTimer.Start();
        }

        void StopVibration()
        {
            vibTimer.Stop();
            if (vibrating)
            {
                XInputNative.TryVibrate(activeSlot, 0, 0);
                vibrating = false;
            }
        }

        void PollController()
        {
            XInputNative.XINPUT_STATE state;
            bool ok = XInputNative.TryGetState(activeSlot, out state);
            gamepadVisual.UpdateState(ok, state.Gamepad);
            vibrateButton.Enabled = ok;

            if (!ok)
            {
                controllerStatus.Set("Controller Status", "Slot " + (activeSlot + 1) + " \u2022 Not Detected", Theme.Muted);
                activeInputsLabel.Text = "No XInput gamepad responding on slot " + (activeSlot + 1) + ".";
                return;
            }

            controllerStatus.Set("Controller Status", "Connected \u2022 Player " + (activeSlot + 1), Theme.Good);

            List<string> pressed = new List<string>();
            ushort b = state.Gamepad.wButtons;
            if ((b & XInputNative.A) != 0) pressed.Add("A");
            if ((b & XInputNative.B) != 0) pressed.Add("B");
            if ((b & XInputNative.X) != 0) pressed.Add("X");
            if ((b & XInputNative.Y) != 0) pressed.Add("Y");
            if ((b & XInputNative.LEFT_SHOULDER) != 0) pressed.Add("LB");
            if ((b & XInputNative.RIGHT_SHOULDER) != 0) pressed.Add("RB");
            if ((b & XInputNative.BACK) != 0) pressed.Add("View");
            if ((b & XInputNative.START) != 0) pressed.Add("Menu");
            if ((b & XInputNative.LEFT_THUMB) != 0) pressed.Add("L3");
            if ((b & XInputNative.RIGHT_THUMB) != 0) pressed.Add("R3");
            if ((b & XInputNative.DPAD_UP) != 0) pressed.Add("D-Up");
            if ((b & XInputNative.DPAD_DOWN) != 0) pressed.Add("D-Down");
            if ((b & XInputNative.DPAD_LEFT) != 0) pressed.Add("D-Left");
            if ((b & XInputNative.DPAD_RIGHT) != 0) pressed.Add("D-Right");
            if (state.Gamepad.bLeftTrigger > 15) pressed.Add("LT (" + (state.Gamepad.bLeftTrigger * 100 / 255) + "%)");
            if (state.Gamepad.bRightTrigger > 15) pressed.Add("RT (" + (state.Gamepad.bRightTrigger * 100 / 255) + "%)");

            activeInputsLabel.Text = pressed.Count > 0
                ? "Active:\r\n" + string.Join(", ", pressed.ToArray())
                : "Controller ready.\r\nPress buttons, move sticks, or pull triggers to verify.";
        }

        void RefreshKbmSummary()
        {
            ControlSet cs = ControlSet.Load();
            mouseLookBadge.Set("Mouse Look", cs.Mouse ? string.Format("Enabled \u2022 Sens {0:0.0}x", cs.Sensitivity) : "Disabled",
                cs.Mouse ? Theme.Cyan : Theme.Muted);
            invertYBadge.Set("Mouse Y-Axis", cs.InvertY ? "Inverted" : "Normal",
                cs.InvertY ? Theme.Gold : Theme.Good);
        }
    }
}
