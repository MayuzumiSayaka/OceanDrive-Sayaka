// Built-in extensible Trainer hub for Ocean Drive.
// Add new cheats by appending a TrainerOption entry to Options[]; layout, persistence, and env export are automatic.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Windows.Forms;

namespace OceanDrive
{
    class TrainerOption
    {
        public readonly string Key;
        public readonly string EnvName;
        public readonly string Category;
        public readonly string Title;
        public readonly string Description;
        public readonly string Tag;

        public TrainerOption(string key, string envName, string category, string title, string description, string tag)
        {
            Key = key;
            EnvName = envName;
            Category = category;
            Title = title;
            Description = description;
            Tag = tag ?? "";
        }
    }

    class TrainerPage
    {
        public static readonly TrainerOption[] Options = new TrainerOption[] {
            new TrainerOption("god_mode", "VICTORY_TRAINER_GOD_MODE", "Player",
                "Invincibility (God Mode)", "Ignore incoming player damage and fatal impacts.", "PLAYER"),
            new TrainerOption("infinite_stamina", "VICTORY_TRAINER_INF_STAMINA", "Player",
                "Infinite Sprint & Stamina", "Prevent stamina drain while running, climbing, or dodging.", "PLAYER"),
            new TrainerOption("super_speed", "VICTORY_TRAINER_SPEED_BOOST", "Player",
                "Movement Speed Boost", "Apply a faster on-foot movement and sprint multiplier.", "TUNING"),

            new TrainerOption("freeze_time", "VICTORY_TRAINER_FREEZE_TIME", "World & Time",
                "Freeze Time of Day", "Lock sun angle, sky lighting, and weather progression.", "WORLD"),
            new TrainerOption("no_police", "VICTORY_TRAINER_NO_WANTED", "World & Time",
                "Clear & Lock Wanted Level", "Keep pursuit intensity and police response at zero.", "STEALTH"),
            new TrainerOption("free_camera", "VICTORY_TRAINER_FREE_CAM", "World & Time",
                "Free Camera / Photo Mode", "Detach camera freely for exploration and screenshots.", "CAMERA"),

            new TrainerOption("infinite_ammo", "VICTORY_TRAINER_INF_AMMO", "Vehicles & Weapons",
                "Infinite Ammo & No Reload", "Freeze magazine and reserve ammunition counts.", "COMBAT"),
            new TrainerOption("vehicle_god", "VICTORY_TRAINER_VEHICLE_GOD", "Vehicles & Weapons",
                "Indestructible Vehicle", "Prevent chassis damage, tire blowouts, and engine stalls.", "VEHICLE"),
            new TrainerOption("vehicle_boost", "VICTORY_TRAINER_VEHICLE_BOOST", "Vehicles & Weapons",
                "Super Nitro & Torque", "Unlock boosted acceleration and top-speed scaling.", "VEHICLE")
        };

        static readonly string[] Categories = { "Player", "World & Time", "Vehicles & Weapons" };

        readonly Store store;
        readonly List<ToggleSwitch> toggles = new List<ToggleSwitch>();
        readonly ToggleSwitch masterSwitch;
        readonly PillBadge masterBadge;
        readonly Label masterSummary;

        public event EventHandler Changed;

        public TrainerPage(Store store, Panel page)
        {
            this.store = store;

            GamingCard masterCard = new GamingCard
            {
                Location = new Point(0, 4),
                Size = new Size(760, 114),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };

            Label masterTitle = Theme.Label("Trainer Master Switch", Theme.CardTitle, Theme.Text);
            masterTitle.Location = new Point(22, 16);
            masterCard.Controls.Add(masterTitle);

            masterBadge = new PillBadge
            {
                Location = new Point(22, 46),
                Size = new Size(190, 48)
            };
            masterCard.Controls.Add(masterBadge);

            masterSummary = new Label
            {
                Location = new Point(226, 48),
                Size = new Size(340, 46),
                Font = Theme.Small,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel
            };
            masterCard.Controls.Add(masterSummary);

            Button resetButton = Theme.Button("Reset all", false);
            resetButton.Location = new Point(580, 38);
            resetButton.Size = new Size(92, 34);
            resetButton.Click += delegate { ResetAll(); };
            masterCard.Controls.Add(resetButton);

            masterSwitch = new ToggleSwitch
            {
                Location = new Point(688, 43),
                OnColor = Theme.Cyan,
                Checked = store.Get("trainer_enabled", "0") == "1",
                AccessibleName = "Enable Trainer"
            };
            masterSwitch.CheckedChanged += delegate
            {
                store.Set("trainer_enabled", masterSwitch.Checked ? "1" : "0");
                store.Save();
                SyncState();
                RaiseChanged();
            };
            masterCard.Controls.Add(masterSwitch);
            page.Controls.Add(masterCard);

            int y = masterCard.Bottom + 16;
            for (int c = 0; c < Categories.Length; c++)
            {
                string cat = Categories[c];
                Color catAccent = c == 0 ? Theme.Accent : c == 1 ? Theme.Cyan : Theme.Gold;
                List<TrainerOption> items = new List<TrainerOption>();
                foreach (TrainerOption opt in Options)
                    if (opt.Category == cat) items.Add(opt);
                if (items.Count == 0) continue;

                GamingCard catCard = new GamingCard
                {
                    Location = new Point(0, y),
                    Size = new Size(760, 56 + items.Count * 62),
                    AccentStripe = catAccent
                };

                Label catHead = Theme.Label(cat.ToUpperInvariant(), Theme.Kicker, catAccent);
                catHead.Location = new Point(22, 14);
                catCard.Controls.Add(catHead);

                Label catCount = Theme.Label(items.Count + " modules", Theme.Small, Theme.Muted);
                catCount.Location = new Point(676, 12);
                catCard.Controls.Add(catCount);

                int ry = 42;
                for (int i = 0; i < items.Count; i++)
                {
                    TrainerOption opt = items[i];
                    if (i > 0)
                    {
                        Panel divider = new Panel
                        {
                            BackColor = Theme.Border,
                            Location = new Point(22, ry - 4),
                            Size = new Size(716, 1)
                        };
                        catCard.Controls.Add(divider);
                    }

                    Label title = Theme.Label(opt.Title, Scaling.Font("Segoe UI Semibold", 10f), Theme.Text);
                    title.Location = new Point(22, ry + 4);
                    catCard.Controls.Add(title);

                    if (opt.Tag.Length > 0)
                    {
                        Label tag = Theme.Label(opt.Tag, Theme.Kicker, Theme.Muted);
                        tag.Location = new Point(22 + title.PreferredWidth + 10, ry + 8);
                        catCard.Controls.Add(tag);
                    }

                    Label desc = Theme.Label(opt.Description, Theme.Small, Theme.Dim);
                    desc.Location = new Point(22, ry + 27);
                    catCard.Controls.Add(desc);

                    ToggleSwitch sw = new ToggleSwitch
                    {
                        Location = new Point(688, ry + 13),
                        OnColor = catAccent,
                        Checked = store.Get("trainer_" + opt.Key, "0") == "1",
                        AccessibleName = opt.Title,
                        Tag = opt
                    };
                    sw.CheckedChanged += delegate(object sender, EventArgs args)
                    {
                        ToggleSwitch changed = (ToggleSwitch)sender;
                        TrainerOption option = (TrainerOption)changed.Tag;
                        store.Set("trainer_" + option.Key, changed.Checked ? "1" : "0");
                        store.Save();
                        SyncState();
                        RaiseChanged();
                    };
                    toggles.Add(sw);
                    catCard.Controls.Add(sw);

                    ry += 62;
                }

                page.Controls.Add(catCard);
                y = catCard.Bottom + 14;
            }

            Label note = Theme.Label(
                "Trainer switches are stored per launcher profile and passed to victory.exe via VICTORY_TRAINER_* switches (without invalidating translated shaders).",
                Theme.Small, Theme.Muted);
            note.MaximumSize = new Size(760, 0);
            note.Location = new Point(4, y + 2);
            page.Controls.Add(note);
            page.AutoScrollMinSize = new Size(0, note.Bottom + 24);

            SyncState();
        }

        public bool IsEnabled { get { return masterSwitch.Checked; } }

        public int ActiveCount
        {
            get
            {
                if (!masterSwitch.Checked) return 0;
                int count = 0;
                foreach (ToggleSwitch sw in toggles) if (sw.Checked) count++;
                return count;
            }
        }

        public static void ApplyEnv(Store store, Dictionary<string, string> env)
        {
            if (store.Get("trainer_enabled", "0") != "1") return;
            env["VICTORY_TRAINER"] = "1";
            foreach (TrainerOption opt in Options)
            {
                if (store.Get("trainer_" + opt.Key, "0") == "1")
                    env[opt.EnvName] = "1";
            }
        }

        void ResetAll()
        {
            masterSwitch.Checked = false;
            store.Set("trainer_enabled", "0");
            foreach (ToggleSwitch sw in toggles)
            {
                TrainerOption opt = (TrainerOption)sw.Tag;
                sw.Checked = false;
                store.Set("trainer_" + opt.Key, "0");
            }
            store.Save();
            SyncState();
            RaiseChanged();
        }

        void SyncState()
        {
            bool enabled = masterSwitch.Checked;
            foreach (ToggleSwitch sw in toggles)
                sw.Enabled = enabled;

            int active = ActiveCount;
            if (!enabled)
            {
                masterBadge.Set("Trainer Status", "Stock / Disabled", Theme.Muted);
                masterSummary.Text = "Turn on the master switch to activate presets below.\r\nYour module toggles remain saved between launches.";
            }
            else
            {
                masterBadge.Set("Trainer Status", active == 0 ? "Armed (0 active)" : active + " module" + (active == 1 ? "" : "s") + " active", Theme.Cyan);
                masterSummary.Text = active == 0
                    ? "Trainer runtime hook is armed with no active overrides."
                    : active + " runtime cheat module" + (active == 1 ? "" : "s") + " queued for the next launch.";
            }
        }

        void RaiseChanged()
        {
            EventHandler handler = Changed;
            if (handler != null) handler(this, EventArgs.Empty);
        }
    }
}
