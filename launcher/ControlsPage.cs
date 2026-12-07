// Unified Controls page: single active input selector (Keyboard & Mouse or Controller) that switches the view below.
// Keyboard & Mouse offers inline mouse/camera customization + quick bindings summary + gamified editor;
// Controller offers a live XInput gamepad tester & vibration check.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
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

            // Analog triggers LT / RT
            DrawTriggerBar(g, new Rectangle(48, 10, 164, 28), "LT", connected ? pad.bLeftTrigger : (byte)0, Theme.Cyan);
            DrawTriggerBar(g, new Rectangle(w - 212, 10, 164, 28), "RT", connected ? pad.bRightTrigger : (byte)0, Theme.Accent);

            // Bumpers LB / RB
            DrawPillButton(g, new Rectangle(48, 44, 144, 26), "LB", Has(connected ? pad.wButtons : (ushort)0, XInputNative.LEFT_SHOULDER), Theme.Cyan);
            DrawPillButton(g, new Rectangle(w - 192, 44, 144, 26), "RB", Has(connected ? pad.wButtons : (ushort)0, XInputNative.RIGHT_SHOULDER), Theme.Cyan);

            // Main controller housing silhouette
            Rectangle body = new Rectangle(28, 82, w - 56, h - 120);
            using (SolidBrush bodyBrush = new SolidBrush(Theme.Surface))
                Draw.FillRoundRect(g, bodyBrush, body, 36);
            using (Pen bodyPen = new Pen(connected ? Theme.BorderBright : Theme.Border, 1.4f))
                Draw.DrawRoundRect(g, bodyPen, body, 36);

            ushort btn = connected ? pad.wButtons : (ushort)0;

            // Top-center View / Guide / Menu row
            int mid = w / 2;
            DrawPillButton(g, new Rectangle(mid - 86, 104, 52, 24), "VIEW", Has(btn, XInputNative.BACK), Theme.Gold);
            DrawPillButton(g, new Rectangle(mid + 34, 104, 52, 24), "MENU", Has(btn, XInputNative.START), Theme.Gold);

            Rectangle guide = new Rectangle(mid - 16, 100, 32, 32);
            using (SolidBrush gb = new SolidBrush(connected ? Color.FromArgb(40, Theme.Cyan) : Theme.Panel))
                g.FillEllipse(gb, guide);
            using (Pen gp = new Pen(connected ? Theme.Cyan : Theme.Border, 1.5f))
                g.DrawEllipse(gp, guide);
            TextRenderer.DrawText(g, "OD", Theme.Kicker, guide, connected ? Theme.Cyan : Theme.Muted,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            // Left Stick (upper-left)
            float lx = connected ? NormThumb(pad.sThumbLX) : 0f;
            float ly = connected ? NormThumb(pad.sThumbLY) : 0f;
            DrawThumbStick(g, new Point(110, 204), 44, lx, ly, Has(btn, XInputNative.LEFT_THUMB), "L3", Theme.Cyan);

            // ABXY buttons (upper-right diamond)
            Point abxy = new Point(w - 110, 204);
            DrawFaceButton(g, new Point(abxy.X, abxy.Y - 32), "Y", Has(btn, XInputNative.Y), Theme.Gold);
            DrawFaceButton(g, new Point(abxy.X - 32, abxy.Y), "X", Has(btn, XInputNative.X), Theme.Cyan);
            DrawFaceButton(g, new Point(abxy.X + 32, abxy.Y), "B", Has(btn, XInputNative.B), Theme.Accent);
            DrawFaceButton(g, new Point(abxy.X, abxy.Y + 32), "A", Has(btn, XInputNative.A), Theme.Good);

            // D-Pad (lower-left)
            DrawDpad(g, new Point(184, 330), btn);

            // Right Stick (lower-right)
            float rx = connected ? NormThumb(pad.sThumbRX) : 0f;
            float ry = connected ? NormThumb(pad.sThumbRY) : 0f;
            DrawThumbStick(g, new Point(w - 184, 330), 44, rx, ry, Has(btn, XInputNative.RIGHT_THUMB), "R3", Theme.Accent);

            // Bottom telemetry footer
            Rectangle telRect = new Rectangle(24, h - 32, w - 48, 24);
            string tel = connected
                ? string.Format("Left Stick ({0:+0.00;-0.00;0.00}, {1:+0.00;-0.00;0.00})   \u2022   Right Stick ({2:+0.00;-0.00;0.00}, {3:+0.00;-0.00;0.00})", lx, ly, rx, ry)
                : "No controller detected on this slot — connect & press a button.";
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

            int dz = (int)(radius * 0.24f);
            Rectangle dzRect = new Rectangle(center.X - dz, center.Y - dz, dz * 2, dz * 2);
            using (Pen dp = new Pen(Theme.Border, 1f))
            {
                dp.DashStyle = DashStyle.Dot;
                g.DrawEllipse(dp, dzRect);
            }

            using (Pen cp = new Pen(Theme.Border, 1f))
            {
                g.DrawLine(cp, center.X - radius + 6, center.Y, center.X + radius - 6, center.Y);
                g.DrawLine(cp, center.X, center.Y - radius + 6, center.X, center.Y + radius - 6);
            }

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

    class ControlsPage
    {
        readonly Form owner;
        readonly Store store;
        readonly Panel[] subPages = new Panel[2];
        readonly NavButton[] slotButtons = new NavButton[4];

        // Unified active input selector
        readonly NavButton modeKbm;
        readonly NavButton modeController;

        // KBM customization + summary widgets
        readonly PillBadge mouseLookBadge;
        readonly PillBadge bindingsSummaryBadge;
        readonly ToggleSwitch mouseSwitch;
        readonly ToggleSwitch invertSwitch;
        readonly Label sensLabel;
        readonly Label quickBindingsLabel;
        readonly Label resetStatusLabel;

        // Controller widgets
        readonly GamepadVisual gamepadVisual;
        readonly PillBadge controllerStatus;
        readonly Label activeInputsLabel;
        readonly Button vibrateButton;
        readonly System.Windows.Forms.Timer pollTimer = new System.Windows.Forms.Timer();
        readonly System.Windows.Forms.Timer vibTimer = new System.Windows.Forms.Timer();

        int activeSlot;
        bool pageActive;
        bool vibrating;
        bool suppressingKbm;

        public event EventHandler InputModeChanged;

        public ControlsPage(Form owner, Store store, Panel page)
        {
            this.owner = owner;
            this.store = store;

            // ---- Top Bar: Single Input Selector (also switches content below) ----
            modeKbm = new NavButton
            {
                Text = "Keyboard & Mouse",
                Glyph = "\u2328",
                Location = new Point(0, 2),
                Size = new Size(248, 38),
                AccessibleName = "Select Keyboard and Mouse controls"
            };
            modeKbm.Click += delegate { SetInputMode("kbm"); };
            page.Controls.Add(modeKbm);

            modeController = new NavButton
            {
                Text = "Controller",
                Glyph = "\u25CE",
                Location = new Point(258, 2),
                Size = new Size(196, 38),
                AccessibleName = "Select Controller controls"
            };
            modeController.Click += delegate { SetInputMode("controller"); };
            page.Controls.Add(modeController);

            Label modeHint = Theme.Label("Choose your active control device to play with and configure it below.", Theme.Small, Theme.Muted);
            modeHint.Location = new Point(472, 12);
            page.Controls.Add(modeHint);

            // ---- Panel 0: Keyboard & Mouse ----
            Panel kbmPanel = new Panel
            {
                Location = new Point(0, 52),
                Size = new Size(880, 534),
                BackColor = Theme.Back,
                Visible = true
            };
            subPages[0] = kbmPanel;

            GamingCard mouseCard = new GamingCard
            {
                Location = Point.Empty,
                Size = new Size(540, 534),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };
            Label mouseHead = Theme.Label("MOUSE & CAMERA CUSTOMIZATION", Theme.Kicker, Theme.Cyan);
            mouseHead.Location = new Point(22, 16);
            mouseCard.Controls.Add(mouseHead);

            mouseLookBadge = new PillBadge { Location = new Point(22, 44), Size = new Size(496, 52) };
            mouseCard.Controls.Add(mouseLookBadge);

            // Raw Mouse Look row
            Panel r1 = MakeRowPanel(22, 110, 496, 52);
            Label mouseLbl = Theme.Label("Raw Mouse Look (cursor hidden over game)", Theme.Body, Theme.Text);
            mouseLbl.Location = new Point(16, 16);
            r1.Controls.Add(mouseLbl);
            mouseSwitch = new ToggleSwitch { Location = new Point(434, 14), OnColor = Theme.Cyan, AccessibleName = "Raw Mouse Look" };
            mouseSwitch.CheckedChanged += delegate
            {
                if (suppressingKbm) return;
                ControlSet cs = ControlSet.Load();
                cs.Mouse = mouseSwitch.Checked;
                cs.Save();
                RefreshKbmSummary();
            };
            r1.Controls.Add(mouseSwitch);
            mouseCard.Controls.Add(r1);

            // Invert Mouse Y row
            Panel r2 = MakeRowPanel(22, 172, 496, 52);
            Label invLbl = Theme.Label("Invert Mouse Y-Axis", Theme.Body, Theme.Text);
            invLbl.Location = new Point(16, 16);
            r2.Controls.Add(invLbl);
            invertSwitch = new ToggleSwitch { Location = new Point(434, 14), OnColor = Theme.Gold, AccessibleName = "Invert Mouse Y-Axis" };
            invertSwitch.CheckedChanged += delegate
            {
                if (suppressingKbm) return;
                ControlSet cs = ControlSet.Load();
                cs.InvertY = invertSwitch.Checked;
                cs.Save();
                RefreshKbmSummary();
            };
            r2.Controls.Add(invertSwitch);
            mouseCard.Controls.Add(r2);

            // Mouse Sensitivity row
            Panel r3 = MakeRowPanel(22, 234, 496, 56);
            Label sensTitle = Theme.Label("Mouse Sensitivity", Theme.Body, Theme.Text);
            sensTitle.Location = new Point(16, 18);
            r3.Controls.Add(sensTitle);

            Button sensMinus = Theme.Button("-", false);
            sensMinus.Location = new Point(310, 13);
            sensMinus.Size = new Size(38, 30);
            sensMinus.AccessibleName = "Decrease sensitivity";
            sensMinus.Click += delegate { StepSensitivity(-0.5); };
            r3.Controls.Add(sensMinus);

            sensLabel = new Label
            {
                Location = new Point(352, 15),
                Size = new Size(84, 26),
                Font = Scaling.Font("Segoe UI Semibold", 11f, FontStyle.Bold),
                ForeColor = Theme.Cyan,
                BackColor = Theme.Surface,
                TextAlign = ContentAlignment.MiddleCenter
            };
            r3.Controls.Add(sensLabel);

            Button sensPlus = Theme.Button("+", false);
            sensPlus.Location = new Point(440, 13);
            sensPlus.Size = new Size(38, 30);
            sensPlus.AccessibleName = "Increase sensitivity";
            sensPlus.Click += delegate { StepSensitivity(0.5); };
            r3.Controls.Add(sensPlus);
            mouseCard.Controls.Add(r3);

            Label previewHead = Theme.Label("CURRENT KEYBIND SNAPSHOT", Theme.Kicker, Theme.Muted);
            previewHead.Location = new Point(22, 312);
            mouseCard.Controls.Add(previewHead);

            quickBindingsLabel = new Label
            {
                Location = new Point(22, 336),
                Size = new Size(496, 176),
                Font = Theme.Body,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel
            };
            mouseCard.Controls.Add(quickBindingsLabel);
            kbmPanel.Controls.Add(mouseCard);

            GamingCard kbmSide = new GamingCard
            {
                Location = new Point(554, 0),
                Size = new Size(326, 534),
                AccentStripe = Theme.Accent,
                TopStripe = true
            };
            Label kbmSideHead = Theme.Label("KEYBINDINGS & ACTIONS", Theme.Kicker, Theme.Accent);
            kbmSideHead.Location = new Point(20, 16);
            kbmSide.Controls.Add(kbmSideHead);

            bindingsSummaryBadge = new PillBadge { Location = new Point(20, 44), Size = new Size(286, 52) };
            kbmSide.Controls.Add(bindingsSummaryBadge);

            Button editBindings = Theme.Button("Customize Keybindings", true);
            editBindings.Location = new Point(20, 114);
            editBindings.Size = new Size(286, 46);
            editBindings.Click += delegate
            {
                using (ControlsForm form = new ControlsForm(false))
                    form.ShowDialog(this.owner);
                RefreshKbmSummary();
            };
            kbmSide.Controls.Add(editBindings);

            Button resetKeys = Theme.Button("Reset Default Keys", false);
            resetKeys.Location = new Point(20, 172);
            resetKeys.Size = new Size(286, 36);
            resetKeys.Click += delegate
            {
                ActionBindings ab = new ActionBindings();
                ab.Reset();
                ab.Save();
                resetStatusLabel.Text = "Default keyboard bindings restored.";
                RefreshKbmSummary();
            };
            kbmSide.Controls.Add(resetKeys);

            resetStatusLabel = new Label
            {
                Location = new Point(20, 218),
                Size = new Size(286, 24),
                Font = Theme.Small,
                ForeColor = Theme.Good,
                BackColor = Theme.Panel,
                Text = ""
            };
            kbmSide.Controls.Add(resetStatusLabel);

            Panel kbmRule = new Panel { BackColor = Theme.Border, Location = new Point(20, 250), Size = new Size(286, 1) };
            kbmSide.Controls.Add(kbmRule);

            Label kbmHelp = new Label
            {
                Location = new Point(20, 266),
                Size = new Size(286, 240),
                Font = Theme.Body,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel,
                Text =
                    "Customize walking, driving, flying, combat, and menu keys across every category, or search all game actions.\r\n\r\n" +
                    "Keyboard & Mouse mode uses native PC bindings without controller aim assist."
            };
            kbmSide.Controls.Add(kbmHelp);
            kbmPanel.Controls.Add(kbmSide);
            page.Controls.Add(kbmPanel);

            // ---- Panel 1: Controller ----
            Panel controllerPanel = new Panel
            {
                Location = new Point(0, 52),
                Size = new Size(880, 534),
                BackColor = Theme.Back,
                Visible = false
            };
            subPages[1] = controllerPanel;

            GamingCard padCard = new GamingCard
            {
                Location = Point.Empty,
                Size = new Size(540, 534),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };
            Label padHead = Theme.Label("LIVE CONTROLLER TESTER (XINPUT)", Theme.Kicker, Theme.Cyan);
            padHead.Location = new Point(20, 16);
            padCard.Controls.Add(padHead);

            gamepadVisual = new GamepadVisual
            {
                Location = new Point(14, 42),
                Size = new Size(512, 478)
            };
            padCard.Controls.Add(gamepadVisual);
            controllerPanel.Controls.Add(padCard);

            GamingCard padSide = new GamingCard
            {
                Location = new Point(554, 0),
                Size = new Size(326, 534),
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
                Text = "Supports Xbox (XInput) & DualSense / DualShock 4.\r\nController mode uses native console stick & aim response."
            };
            padSide.Controls.Add(padNote);
            controllerPanel.Controls.Add(padSide);
            page.Controls.Add(controllerPanel);

            page.AutoScrollMinSize = new Size(0, kbmPanel.Bottom + 12);

            pollTimer.Interval = 33;
            pollTimer.Tick += delegate { PollController(); };

            vibTimer.Interval = 350;
            vibTimer.Tick += delegate { StopVibration(); };

            SyncInputMode();
            RefreshKbmSummary();
        }

        static Panel MakeRowPanel(int x, int y, int w, int h)
        {
            return new Panel
            {
                Location = new Point(x, y),
                Size = new Size(w, h),
                BackColor = Theme.Surface
            };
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

        public void SyncInputMode()
        {
            bool controller = store.Get("input", "kbm") == "controller";
            modeKbm.Selected = !controller;
            modeKbm.SetBadge(!controller ? "ACTIVE" : "", Theme.Good);
            modeController.Selected = controller;
            modeController.SetBadge(controller ? "ACTIVE" : "", Theme.Good);
            subPages[0].Visible = !controller;
            subPages[1].Visible = controller;
            if (!controller) RefreshKbmSummary();
            UpdatePolling();
        }

        void SetInputMode(string mode)
        {
            store.Set("input", mode);
            store.Save();
            SyncInputMode();
            EventHandler handler = InputModeChanged;
            if (handler != null) handler(this, EventArgs.Empty);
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
            if (pageActive && subPages[1].Visible)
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

        void StepSensitivity(double delta)
        {
            ControlSet cs = ControlSet.Load();
            cs.Sensitivity = Math.Round(Math.Max(0.5, Math.Min(10.0, cs.Sensitivity + delta)), 2);
            cs.Save();
            RefreshKbmSummary();
        }

        void RefreshKbmSummary()
        {
            ControlSet cs = ControlSet.Load();
            suppressingKbm = true;
            mouseSwitch.Checked = cs.Mouse;
            invertSwitch.Checked = cs.InvertY;
            sensLabel.Text = cs.Sensitivity.ToString("0.0#", CultureInfo.InvariantCulture) + "x";
            suppressingKbm = false;

            mouseLookBadge.Set("Mouse Look", cs.Mouse ? string.Format("Enabled \u2022 {0:0.0#}x Sensitivity", cs.Sensitivity) : "Disabled",
                cs.Mouse ? Theme.Cyan : Theme.Muted);

            ActionBindings ab = ActionBindings.Load();
            int customCount = 0;
            for (int i = 0; i < ActionBindings.Rows.Length; i++)
            {
                if (ab.Keys[i * 2] != ActionBindings.Rows[i].Primary || ab.Keys[i * 2 + 1] != ActionBindings.Rows[i].Secondary)
                    customCount++;
            }
            bindingsSummaryBadge.Set("Keyboard Profile",
                customCount == 0 ? "Default Presets" : customCount + " Customized Binding" + (customCount == 1 ? "" : "s"),
                customCount == 0 ? Theme.Cyan : Theme.Accent);

            quickBindingsLabel.Text =
                string.Format("Move:  {0} / {1} / {2} / {3}    \u2022    Sprint:  {4}    \u2022    Jump:  {5}\r\n",
                    KeyFor(ab, "forward"), KeyFor(ab, "left"), KeyFor(ab, "back"), KeyFor(ab, "right"),
                    KeyFor(ab, "sprint"), KeyFor(ab, "jump")) +
                string.Format("Enter Vehicle:  {0}    \u2022    Reload:  {1}    \u2022    Aim / Fire:  {2} / {3}\r\n",
                    KeyFor(ab, "enter"), KeyFor(ab, "reload"), KeyFor(ab, "aim"), KeyFor(ab, "fire")) +
                string.Format("Weapon Wheel:  {0}    \u2022    Cover:  {1}    \u2022    Map:  {2}",
                    KeyFor(ab, "wheel"), KeyFor(ab, "cover"), KeyFor(ab, "map"));
        }

        static string KeyFor(ActionBindings ab, string id)
        {
            for (int i = 0; i < ActionBindings.Rows.Length; i++)
            {
                if (ActionBindings.Rows[i].Id == id)
                    return ControlSet.KeyName(ab.Keys[i * 2] != 0 ? ab.Keys[i * 2] : ab.Keys[i * 2 + 1]);
            }
            return "-";
        }
    }
}
