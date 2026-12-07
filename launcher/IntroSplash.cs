// Original Vice City-inspired 80s synthwave startup sound effect and neon sunset splash animation.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Media;
using System.Text;
using System.Windows.Forms;

namespace OceanDrive
{
    static class IntroAudio
    {
        // Band-limited warm analog saw wave (first 5 harmonics) to avoid digital aliasing.
        static double WarmSaw(double phase)
        {
            return Math.Sin(phase)
                + 0.42 * Math.Sin(phase * 2.0)
                + 0.22 * Math.Sin(phase * 3.0)
                + 0.10 * Math.Sin(phase * 4.0)
                + 0.04 * Math.Sin(phase * 5.0);
        }

        // Classic 80s FM bell chime (DX7-inspired harmonic pair).
        static double SynthBell(double t, double startSec, double freq)
        {
            double dt = t - startSec;
            if (dt < 0.0) return 0.0;
            double attack = Math.Min(1.0, dt / 0.012);
            double decay = Math.Exp(-dt * 3.4);
            double mod = 0.65 * Math.Exp(-dt * 7.0) * Math.Sin(2.0 * Math.PI * (freq * 2.0) * dt);
            double carrier = Math.Sin(2.0 * Math.PI * freq * dt + mod);
            return attack * decay * (carrier + 0.28 * Math.Exp(-dt * 5.5) * Math.Sin(2.0 * Math.PI * freq * 3.0 * dt));
        }

        public static MemoryStream BuildSynthwaveSting()
        {
            const int sampleRate = 44100;
            const double durationSec = 1.65;
            int totalSamples = (int)(sampleRate * durationSec);
            int dataBytes = totalSamples * 4; // 16-bit stereo

            MemoryStream ms = new MemoryStream(44 + dataBytes);
            BinaryWriter w = new BinaryWriter(ms, Encoding.ASCII);

            // Standard RIFF/WAVE header
            w.Write(Encoding.ASCII.GetBytes("RIFF"));
            w.Write(36 + dataBytes);
            w.Write(Encoding.ASCII.GetBytes("WAVE"));
            w.Write(Encoding.ASCII.GetBytes("fmt "));
            w.Write(16);
            w.Write((short)1);   // PCM
            w.Write((short)2);   // Stereo
            w.Write(sampleRate);
            w.Write(sampleRate * 4);
            w.Write((short)4);
            w.Write((short)16);
            w.Write(Encoding.ASCII.GetBytes("data"));
            w.Write(dataBytes);

            double[] padFreqs = { 110.00, 164.81, 220.00, 261.63, 329.63, 392.00, 493.88 }; // Lush Am9 night-drive pad
            double[] arpStarts = { 0.03, 0.14, 0.25, 0.37, 0.49 };
            double[] arpFreqs = { 440.00, 523.25, 659.25, 783.99, 987.77 };
            double[] arpPans = { -0.45, 0.35, -0.25, 0.40, 0.0 };

            for (int i = 0; i < totalSamples; i++)
            {
                double t = (double)i / sampleRate;

                // Overall envelope: velvet 70ms swell in, hold, warm release from 0.90s -> 1.65s
                double envIn = Math.Min(1.0, t / 0.075);
                double envOut = t > 0.85 ? Math.Max(0.0, Math.Exp(-(t - 0.85) * 3.1)) : 1.0;
                double masterEnv = envIn * envOut;

                // Sub bass foundation
                double sub = 0.24 * Math.Sin(2.0 * Math.PI * 55.0 * t);

                // Detuned Juno-style stereo chorus pad
                double padL = 0.0;
                double padR = 0.0;
                for (int n = 0; n < padFreqs.Length; n++)
                {
                    double f = padFreqs[n];
                    double detune = 0.42 + n * 0.06;
                    double wL = WarmSaw(2.0 * Math.PI * (f - detune) * t);
                    double wR = WarmSaw(2.0 * Math.PI * (f + detune) * t);
                    double voiceWeight = n < 2 ? 0.14 : 0.085;
                    padL += voiceWeight * wL;
                    padR += voiceWeight * wR;
                }

                // Rising 80s FM bell arpeggio with stereo spread
                double bellL = 0.0;
                double bellR = 0.0;
                for (int k = 0; k < arpStarts.Length; k++)
                {
                    double s = 0.24 * SynthBell(t, arpStarts[k], arpFreqs[k]);
                    double pan = arpPans[k];
                    bellL += s * (0.5 - 0.35 * pan);
                    bellR += s * (0.5 + 0.35 * pan);
                }

                double left = masterEnv * (sub + padL) + bellL;
                double right = masterEnv * (sub + padR) + bellR;

                // Gentle soft clipping + scale to 16-bit headroom
                left = Math.Tanh(left * 0.72) * 0.58;
                right = Math.Tanh(right * 0.72) * 0.58;

                short sl = (short)Math.Max(-32767, Math.Min(32767, (int)(left * 32767.0)));
                short sr = (short)Math.Max(-32767, Math.Min(32767, (int)(right * 32767.0)));
                w.Write(sl);
                w.Write(sr);
            }

            w.Flush();
            ms.Position = 0;
            return ms;
        }
    }

    class IntroSplashForm : ScaledForm
    {
        const double DurationMs = 1550.0;
        readonly Stopwatch clock = Stopwatch.StartNew();
        readonly Timer frameTimer = new Timer();
        readonly Font titleFont;
        readonly Font subFont;
        readonly Image appMark;
        double progress;

        public IntroSplashForm()
        {
            Text = Brand.Name;
            Icon = Brand.AppIcon;
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.CenterScreen;
            ShowInTaskbar = false;
            BackColor = Theme.Back;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(640, 360);
            DoubleBuffered = true;
            Opacity = 0.0;

            titleFont = Scaling.Font("Bahnschrift SemiBold", 40f, FontStyle.Bold);
            subFont = Scaling.Font("Segoe UI Semibold", 10.5f, FontStyle.Bold);
            appMark = Brand.AppIcon.ToBitmap();

            Click += delegate { Skip(); };
            KeyDown += delegate { Skip(); };
            MouseDown += delegate { Skip(); };

            frameTimer.Interval = 16;
            frameTimer.Tick += delegate { OnTick(); };
            Shown += delegate { frameTimer.Start(); };
            FormClosing += delegate { frameTimer.Stop(); };
        }

        void Skip()
        {
            frameTimer.Stop();
            Close();
        }

        void OnTick()
        {
            double elapsed = clock.Elapsed.TotalMilliseconds;
            progress = Math.Min(1.0, elapsed / DurationMs);

            if (elapsed < 160.0) Opacity = Math.Min(1.0, elapsed / 160.0);
            else if (elapsed > DurationMs - 240.0) Opacity = Math.Max(0.0, (DurationMs - elapsed) / 240.0);
            else Opacity = 1.0;

            Invalidate();
            if (elapsed >= DurationMs) Skip();
        }

        static double EaseOutCubic(double t)
        {
            double inv = 1.0 - Math.Max(0.0, Math.Min(1.0, t));
            return 1.0 - inv * inv * inv;
        }

        static Color Blend(Color bg, Color fg, double alpha)
        {
            double a = Math.Max(0.0, Math.Min(1.0, alpha));
            int r = (int)(bg.R + (fg.R - bg.R) * a);
            int g = (int)(bg.G + (fg.G - bg.G) * a);
            int b = (int)(bg.B + (fg.B - bg.B) * a);
            return Color.FromArgb(r, g, b);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            int w = ClientSize.Width;
            int h = ClientSize.Height;
            Rectangle full = new Rectangle(0, 0, w - 1, h - 1);

            // Deep night-drive gradient sky
            using (LinearGradientBrush sky = new LinearGradientBrush(full,
                Color.FromArgb(14, 12, 26), Color.FromArgb(44, 15, 42), 90f))
            {
                g.FillRectangle(sky, full);
            }

            // Rising 80s sunset orb with horizontal scanline cutouts
            double sunEase = EaseOutCubic(Math.Min(1.0, progress / 0.72));
            int sunSize = 186;
            int horizonY = (int)(h * 0.61f);
            int sunY = (int)(horizonY - sunSize * 0.78 + (1.0 - sunEase) * 56.0);
            Rectangle sunRect = new Rectangle((w - sunSize) / 2, sunY, sunSize, sunSize);
            using (LinearGradientBrush sunBrush = new LinearGradientBrush(sunRect,
                Color.FromArgb(225, Theme.Gold), Color.FromArgb(205, Theme.Accent), 90f))
            {
                g.FillEllipse(sunBrush, sunRect);
            }

            // Retro sunset stripes across lower half of orb
            using (SolidBrush stripeCut = new SolidBrush(Color.FromArgb(30, 14, 34)))
            {
                for (int s = 0; s < 5; s++)
                {
                    int sy = sunRect.Top + sunSize / 2 + s * 16;
                    if (sy < horizonY) g.FillRectangle(stripeCut, sunRect.Left - 4, sy, sunSize + 8, 3 + s);
                }
            }

            // Ground plane below horizon
            Rectangle ground = new Rectangle(0, horizonY, w, h - horizonY);
            using (LinearGradientBrush gnd = new LinearGradientBrush(ground,
                Color.FromArgb(20, 10, 28), Color.FromArgb(10, 10, 18), 90f))
            {
                g.FillRectangle(gnd, ground);
            }

            // City silhouette along the horizon
            using (SolidBrush city = new SolidBrush(Color.FromArgb(215, 11, 10, 18)))
            {
                int[] heights = { 26, 44, 32, 62, 48, 28, 70, 38, 52, 30, 64, 42, 24, 54, 36, 46, 28, 58, 34 };
                int bx = 18;
                int bw = Math.Max(18, (w - 36) / heights.Length);
                for (int i = 0; i < heights.Length; i++)
                {
                    int bh = (int)(heights[i] * sunEase);
                    g.FillRectangle(city, bx + i * bw, horizonY - bh, bw - 3, bh + 1);
                }
            }

            // Scrolling neon cyan perspective grid
            g.SetClip(ground);
            using (Pen gridPen = new Pen(Color.FromArgb(75, Theme.Cyan), 1f))
            {
                // Horizon glow line
                using (Pen glowLine = new Pen(Color.FromArgb(160, Theme.Accent), 1.5f))
                    g.DrawLine(glowLine, 0, horizonY, w, horizonY);

                // Perspective rays
                int vanishX = w / 2;
                int vanishY = horizonY - 24;
                for (int r = -8; r <= 8; r++)
                {
                    int bottomX = vanishX + r * 86;
                    g.DrawLine(gridPen, vanishX, vanishY, bottomX, h);
                }

                // Scrolling horizontal rails
                double scroll = (progress * 3.5) % 1.0;
                for (int k = 0; k < 7; k++)
                {
                    double t = (k + scroll) / 7.0;
                    int ry = horizonY + (int)(Math.Pow(t, 1.85) * (h - horizonY));
                    g.DrawLine(gridPen, 0, ry, w, ry);
                }
            }
            g.ResetClip();

            // Dark readable scrim behind center typography
            using (LinearGradientBrush scrim = new LinearGradientBrush(new Rectangle(0, 72, w, 176),
                Color.FromArgb(155, 10, 10, 18), Color.FromArgb(175, 14, 12, 24), 90f))
            {
                g.FillRectangle(scrim, 0, 72, w, 176);
            }

            // Title entrance animation
            double textEase = EaseOutCubic(Math.Min(1.0, Math.Max(0.0, (progress - 0.12) / 0.45)));
            int yOffset = (int)((1.0 - textEase) * 18.0);

            if (textEase > 0.02)
            {
                Color scrimMid = Color.FromArgb(24, 14, 34);
                Rectangle titleRect = new Rectangle(0, 118 + yOffset, w, 62);
                TextRenderer.DrawText(g, "OCEAN DRIVE", titleFont, titleRect,
                    Blend(scrimMid, Theme.Text, textEase),
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

                Rectangle subRect = new Rectangle(0, 184 + yOffset, w, 28);
                TextRenderer.DrawText(g, "BY SPAYCO", subFont, subRect,
                    Blend(scrimMid, Theme.Cyan, textEase),
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }

            // Animated neon shimmer bar at bottom
            int barW = w - 120;
            int barX = 60;
            int barY = h - 28;
            using (SolidBrush track = new SolidBrush(Color.FromArgb(120, Theme.Panel)))
                Draw.FillRoundRect(g, track, new Rectangle(barX, barY, barW, 4), 2);
            int fillW = Math.Max(4, (int)(barW * progress));
            Rectangle fillBar = new Rectangle(barX, barY, fillW, 4);
            using (LinearGradientBrush progBrush = new LinearGradientBrush(fillBar, Theme.Cyan, Theme.Accent, 0f))
                Draw.FillRoundRect(g, progBrush, fillBar, 2);

            // Outer glowing border
            using (Pen border = new Pen(Theme.BorderBright, 1.5f))
                g.DrawRectangle(border, 0, 0, w - 1, h - 1);
        }
    }

    static class IntroSplash
    {
        public static void ShowIfInteractive(string[] args)
        {
            if (args != null)
            {
                foreach (string a in args)
                {
                    if (a == "--play" || a == "--prepare") return;
                }
            }

            SoundPlayer player = null;
            MemoryStream wav = null;
            try
            {
                wav = IntroAudio.BuildSynthwaveSting();
                player = new SoundPlayer(wav);
                player.Play();
            }
            catch (Exception)
            {
                // Ignore audio errors on headless/muted systems; splash still plays cleanly.
            }

            try
            {
                using (IntroSplashForm splash = new IntroSplashForm())
                {
                    splash.ShowDialog();
                }
            }
            finally
            {
                if (player != null)
                {
                    try { player.Stop(); player.Dispose(); } catch (Exception) { }
                }
                if (wav != null)
                {
                    try { wav.Dispose(); } catch (Exception) { }
                }
            }
        }
    }
}
