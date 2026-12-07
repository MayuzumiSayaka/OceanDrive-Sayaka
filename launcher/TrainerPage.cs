// Kerosene Mod Menu / Trainer hub inside Ocean Drive.
// Displays the embedded Kerosene logo, manages %LOCALAPPDATA%\victory\mods, auto-updates from GitHub Releases,
// and gives attribution to ACDevkit and upstream contributors.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Windows.Forms;

namespace OceanDrive
{
    class TrainerPage
    {
        readonly Store store;
        readonly Control host;
        readonly ToggleSwitch enableSwitch;
        readonly PillBadge statusBadge;
        readonly PillBadge versionBadge;
        readonly Button installButton;
        readonly Button checkButton;
        readonly Button uninstallButton;
        readonly ProgressBar progressBar;
        readonly Label statusLabel;
        readonly ToggleSwitch autoUpdateSwitch;

        KeroseneRelease latestRelease;
        bool busy;
        bool suppressingToggle;

        public event EventHandler Changed;

        public TrainerPage(Store store, Panel page)
        {
            this.store = store;
            this.host = page;

            // ---- Card 1: Hero & Kerosene Manager ----
            GamingCard heroCard = new GamingCard
            {
                Location = new Point(0, 4),
                Size = new Size(880, 246),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };

            PictureBox logoBox = new PictureBox
            {
                Location = new Point(22, 20),
                Size = new Size(72, 72),
                SizeMode = PictureBoxSizeMode.Zoom,
                BackColor = Theme.Panel,
                Image = KeroseneManager.LoadLogo() ?? Brand.AppIcon.ToBitmap()
            };
            heroCard.Controls.Add(logoBox);

            Label title = Theme.Label("Kerosene Mod Menu & Trainer", Scaling.Font("Segoe UI Semibold", 15.5f, FontStyle.Bold), Theme.Text);
            title.Location = new Point(108, 20);
            heroCard.Controls.Add(title);

            Label subtitle = Theme.Label(
                "Story-mode trainer by ACDevkit & contributors  \u2022  MIT License  \u2022  Press F7 in-game",
                Theme.Body, Theme.Dim);
            subtitle.Location = new Point(110, 50);
            heroCard.Controls.Add(subtitle);

            Label toggleLabel = Theme.Label("ENABLE", Theme.Kicker, Theme.Dim);
            toggleLabel.Location = new Point(758, 34);
            heroCard.Controls.Add(toggleLabel);

            enableSwitch = new ToggleSwitch
            {
                Location = new Point(812, 29),
                OnColor = Theme.Cyan,
                AccessibleName = "Enable Kerosene Trainer"
            };
            enableSwitch.CheckedChanged += delegate { OnToggleChanged(); };
            heroCard.Controls.Add(enableSwitch);

            statusBadge = new PillBadge { Location = new Point(108, 86), Size = new Size(260, 48) };
            heroCard.Controls.Add(statusBadge);

            versionBadge = new PillBadge { Location = new Point(380, 86), Size = new Size(280, 48) };
            heroCard.Controls.Add(versionBadge);

            installButton = Theme.Button("Install Kerosene", true);
            installButton.Location = new Point(22, 152);
            installButton.Size = new Size(182, 34);
            installButton.Click += delegate { InstallOrUpdate(false); };
            heroCard.Controls.Add(installButton);

            checkButton = Theme.Button("Check updates", false);
            checkButton.Location = new Point(216, 152);
            checkButton.Size = new Size(140, 34);
            checkButton.Click += delegate { CheckForUpdates(false, null, null); };
            heroCard.Controls.Add(checkButton);

            Button modsFolderButton = Theme.Button("Open mods folder", false);
            modsFolderButton.Location = new Point(368, 152);
            modsFolderButton.Size = new Size(154, 34);
            modsFolderButton.Click += delegate
            {
                Directory.CreateDirectory(KeroseneManager.ModsDir);
                Process.Start("explorer.exe", "\"" + KeroseneManager.ModsDir + "\"");
            };
            heroCard.Controls.Add(modsFolderButton);

            uninstallButton = Theme.Button("Uninstall", false);
            uninstallButton.Location = new Point(534, 152);
            uninstallButton.Size = new Size(110, 34);
            uninstallButton.Click += delegate { UninstallKerosene(); };
            heroCard.Controls.Add(uninstallButton);

            progressBar = new ProgressBar
            {
                Location = new Point(22, 196),
                Size = new Size(836, 6),
                Visible = false
            };
            heroCard.Controls.Add(progressBar);

            statusLabel = new Label
            {
                Location = new Point(22, 208),
                Size = new Size(560, 24),
                Font = Theme.Small,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel,
                AutoEllipsis = true,
                Text = "Installs into %LOCALAPPDATA%\\victory\\mods (Kerosene.asi + ViceHook.dll)."
            };
            heroCard.Controls.Add(statusLabel);

            autoUpdateSwitch = new ToggleSwitch
            {
                Location = new Point(606, 207),
                OnColor = Theme.Cyan,
                Checked = store.Get("kerosene_auto_update", "1") == "1",
                AccessibleName = "Auto-update Kerosene on startup"
            };
            autoUpdateSwitch.CheckedChanged += delegate
            {
                store.Set("kerosene_auto_update", autoUpdateSwitch.Checked ? "1" : "0");
                store.Save();
            };
            heroCard.Controls.Add(autoUpdateSwitch);

            Label autoUpdateLabel = Theme.Label("Auto-update on startup", Theme.Small, Theme.Text);
            autoUpdateLabel.Location = new Point(662, 210);
            heroCard.Controls.Add(autoUpdateLabel);
            page.Controls.Add(heroCard);

            // ---- Card 2: Included Story-Mode Features ----
            GamingCard featuresCard = new GamingCard
            {
                Location = new Point(0, heroCard.Bottom + 14),
                Size = new Size(880, 164),
                AccentStripe = Theme.Accent
            };

            Label featHead = Theme.Label("IN-GAME FEATURES (F7 IN VICTORY)", Theme.Kicker, Theme.Accent);
            featHead.Location = new Point(22, 16);
            featuresCard.Controls.Add(featHead);

            Label featText = new Label
            {
                Location = new Point(22, 42),
                Size = new Size(836, 108),
                Font = Theme.Body,
                ForeColor = Theme.Text,
                BackColor = Theme.Panel,
                Text =
                    "\u2022  Spawning: 300+ vehicles by category, 2,319 peds, player model changer, bodyguards & custom vehicle paint.\r\n" +
                    "\u2022  Player & Weapons: God mode, invisibility, wanted level control, Noclip, First Person view, infinite ammo & weapon loadouts.\r\n" +
                    "\u2022  World & Menu: Teleport to map landmarks, weather & time control, accent color themes, and custom hotkeys (Menu Settings)."
            };
            featuresCard.Controls.Add(featText);
            page.Controls.Add(featuresCard);

            // ---- Card 3: Credits & Attribution ----
            GamingCard creditsCard = new GamingCard
            {
                Location = new Point(0, featuresCard.Bottom + 14),
                Size = new Size(880, 166),
                AccentStripe = Theme.Gold
            };

            Label credHead = Theme.Label("CREDITS & OPEN-SOURCE LICENSES", Theme.Kicker, Theme.Gold);
            credHead.Location = new Point(22, 16);
            creditsCard.Controls.Add(credHead);

            Label credBody = new Label
            {
                Location = new Point(22, 42),
                Size = new Size(620, 110),
                Font = Theme.Small,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel,
                Text =
                    "Kerosene (MIT) \u2014 Copyright (c) 2026 ACDevkit & Kerosene contributors\r\n" +
                    "ViceHook SDK & larp-support runtime (MIT) \u2014 0x000NULL & ACDevkit\r\n" +
                    "ScriptHook VI GTA VI NativeDB & GTA VI Landmarks Data (gtadb.org) \u2014 CC BY 4.0\r\n" +
                    "Offline story mode only. Keep one copy of Kerosene.asi in mods\\ to avoid double actions."
            };
            creditsCard.Controls.Add(credBody);

            Button githubBtn = Theme.Button("GitHub Repository", false);
            githubBtn.Location = new Point(674, 46);
            githubBtn.Size = new Size(184, 34);
            githubBtn.Click += delegate { Process.Start(KeroseneManager.RepoUrl); };
            creditsCard.Controls.Add(githubBtn);

            Button siteBtn = Theme.Button("Visit kerosene.gg", false);
            siteBtn.Location = new Point(674, 90);
            siteBtn.Size = new Size(184, 34);
            siteBtn.Click += delegate { Process.Start(KeroseneManager.SiteUrl); };
            creditsCard.Controls.Add(siteBtn);

            page.Controls.Add(creditsCard);
            page.AutoScrollMinSize = new Size(0, creditsCard.Bottom + 20);

            SyncUi();
        }

        public bool IsInstalled { get { return KeroseneManager.IsInstalled(); } }
        public bool IsEnabled { get { return KeroseneManager.IsEnabled(); } }
        public string InstalledVersion { get { return KeroseneManager.InstalledVersion(store); } }
        public bool HasUpdate
        {
            get
            {
                return latestRelease != null
                    && KeroseneManager.IsNewerRelease(store.Get("kerosene_version", ""), latestRelease.Tag);
            }
        }

        public void AutoCheckAndUpdate(Func<bool> canModify, Action<string> onBannerStatus)
        {
            if (store.Get("kerosene_auto_update", "1") != "1") return;
            CheckForUpdates(true, canModify, onBannerStatus);
        }

        void OnToggleChanged()
        {
            if (suppressingToggle || busy) return;
            bool wantEnabled = enableSwitch.Checked;
            if (!KeroseneManager.IsInstalled())
            {
                if (wantEnabled) InstallOrUpdate(true);
                else SyncUi();
                return;
            }
            try
            {
                KeroseneManager.SetEnabled(wantEnabled);
                statusLabel.Text = wantEnabled
                    ? "Kerosene enabled. Press F7 inside the game to open the menu."
                    : "Kerosene disabled (renamed to Kerosene.asi.disabled).";
            }
            catch (Exception error)
            {
                statusLabel.Text = "Could not toggle Kerosene: " + error.Message;
            }
            SyncUi();
            RaiseChanged();
        }

        void CheckForUpdates(bool autoInstallIfAvailable, Func<bool> canModify, Action<string> onBannerStatus)
        {
            if (busy) return;
            busy = true;
            SyncUi();
            if (!autoInstallIfAvailable) statusLabel.Text = "Checking GitHub for the latest Kerosene release...";

            ThreadPool.QueueUserWorkItem(delegate
            {
                KeroseneRelease rel = null;
                Exception failure = null;
                try { rel = KeroseneManager.CheckLatest(); }
                catch (Exception error) { failure = error; }

                Ui(delegate
                {
                    busy = false;
                    if (failure != null)
                    {
                        if (!autoInstallIfAvailable)
                            statusLabel.Text = "Kerosene update check failed: " + failure.Message;
                        SyncUi();
                        RaiseChanged();
                        return;
                    }

                    latestRelease = rel;
                    string current = store.Get("kerosene_version", "");
                    bool installed = KeroseneManager.IsInstalled();
                    bool updateReady = installed && KeroseneManager.IsNewerRelease(current, rel.Tag);

                    if (updateReady && autoInstallIfAvailable && (canModify == null || canModify()))
                    {
                        SyncUi();
                        InstallRelease(rel, KeroseneManager.IsEnabled(), onBannerStatus);
                        return;
                    }

                    if (!installed)
                        statusLabel.Text = "Latest Kerosene release available: " + rel.Tag + " (not installed yet).";
                    else if (updateReady)
                        statusLabel.Text = "Update ready: " + rel.Tag + " (installed: " + (current.Length > 0 ? current : "unknown") + ").";
                    else
                        statusLabel.Text = "Kerosene is up to date (" + rel.Tag + ").";

                    SyncUi();
                    RaiseChanged();
                });
            });
        }

        void InstallOrUpdate(bool enableAfter)
        {
            if (busy) return;
            if (latestRelease != null && (!KeroseneManager.IsInstalled() || HasUpdate))
            {
                InstallRelease(latestRelease, enableAfter || !KeroseneManager.IsInstalled() || KeroseneManager.IsEnabled(), null);
                return;
            }

            busy = true;
            SyncUi();
            statusLabel.Text = "Fetching latest Kerosene release from GitHub...";
            ThreadPool.QueueUserWorkItem(delegate
            {
                KeroseneRelease rel = null;
                Exception failure = null;
                try { rel = KeroseneManager.CheckLatest(); }
                catch (Exception error) { failure = error; }

                Ui(delegate
                {
                    busy = false;
                    if (failure != null)
                    {
                        statusLabel.Text = "Could not reach GitHub: " + failure.Message;
                        SyncUi();
                        RaiseChanged();
                        return;
                    }
                    latestRelease = rel;
                    InstallRelease(rel, enableAfter || !KeroseneManager.IsInstalled() || KeroseneManager.IsEnabled(), null);
                });
            });
        }

        void InstallRelease(KeroseneRelease rel, bool enableAfter, Action<string> onBannerStatus)
        {
            if (busy || rel == null) return;
            busy = true;
            progressBar.Value = 0;
            progressBar.Visible = true;
            SyncUi();
            statusLabel.Text = "Downloading Kerosene " + rel.Tag + "...";

            ThreadPool.QueueUserWorkItem(delegate
            {
                Exception failure = null;
                try
                {
                    KeroseneManager.DownloadAndInstall(rel, enableAfter, delegate(int pct)
                    {
                        Ui(delegate
                        {
                            progressBar.Value = Math.Max(0, Math.Min(100, pct));
                            statusLabel.Text = "Downloading Kerosene " + rel.Tag + "... " + pct + "%";
                        });
                    });
                }
                catch (Exception error) { failure = error; }

                Ui(delegate
                {
                    busy = false;
                    progressBar.Visible = false;
                    if (failure != null)
                    {
                        statusLabel.Text = "Install failed: " + failure.Message;
                    }
                    else
                    {
                        store.Set("kerosene_version", rel.Tag);
                        store.Save();
                        string msg = "Kerosene " + rel.Tag + (enableAfter ? " installed and enabled (press F7 in-game)." : " updated (currently disabled).");
                        statusLabel.Text = msg;
                        if (onBannerStatus != null) onBannerStatus("Kerosene auto-updated to " + rel.Tag + ".");
                    }
                    SyncUi();
                    RaiseChanged();
                });
            });
        }

        void UninstallKerosene()
        {
            if (busy || !KeroseneManager.IsInstalled()) return;
            try
            {
                KeroseneManager.Uninstall(store);
                statusLabel.Text = "Kerosene removed from mods folder.";
            }
            catch (Exception error)
            {
                statusLabel.Text = "Could not remove Kerosene: " + error.Message;
            }
            SyncUi();
            RaiseChanged();
        }

        void SyncUi()
        {
            bool installed = KeroseneManager.IsInstalled();
            bool enabled = KeroseneManager.IsEnabled();
            string ver = KeroseneManager.InstalledVersion(store);

            suppressingToggle = true;
            enableSwitch.Checked = installed && enabled;
            enableSwitch.Enabled = !busy;
            suppressingToggle = false;

            installButton.Enabled = !busy && (!installed || HasUpdate || latestRelease == null);
            installButton.Text = !installed ? "Install Kerosene"
                : HasUpdate ? "Update to " + latestRelease.Tag
                : "Reinstall / Update";
            checkButton.Enabled = !busy;
            uninstallButton.Enabled = !busy && installed;

            if (!installed)
            {
                statusBadge.Set("Trainer Status", "Not Installed", Theme.Muted);
                versionBadge.Set("Installed Version", latestRelease != null ? "Latest: " + latestRelease.Tag : "None", Theme.Dim);
            }
            else
            {
                statusBadge.Set("Trainer Status", enabled ? "Enabled (F7)" : "Disabled", enabled ? Theme.Good : Theme.Gold);
                versionBadge.Set("Kerosene", HasUpdate ? ver + " -> " + latestRelease.Tag : ver, HasUpdate ? Theme.Accent : Theme.Cyan);
            }
        }

        void Ui(Action action)
        {
            if (host.IsDisposed) return;
            if (host.InvokeRequired) host.BeginInvoke(action);
            else action();
        }

        void RaiseChanged()
        {
            EventHandler handler = Changed;
            if (handler != null) handler(this, EventArgs.Empty);
        }
    }
}
