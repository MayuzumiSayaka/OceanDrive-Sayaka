using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace OceanDrive
{
    class DomainRecoveryForm : ScaledForm
    {
        readonly TextBox domain;
        readonly Label error;
        public string Feed { get; private set; }

        public DomainRecoveryForm(string current, string problem)
        {
            Text = "Update server unavailable"; Theme.StyleWindow(this);
            BackColor = Theme.Back; ClientSize = new Size(580, 330);
            WindowChrome.AttachDialogChrome(this, false, delegate { DialogResult = DialogResult.Cancel; Close(); });
            StartPosition = FormStartPosition.CenterParent;
            Label title = Theme.Label("We couldn't reach the update server", Theme.Head, Theme.Text);
            title.Location = new Point(24, 22);
            title.MaximumSize = new Size(495, 0);
            Label detail = new Label { Text = "Check your connection, or enter the new Ocean Drive domain.\nThe update and log-upload paths stay the same.",
                Font = Theme.Body, ForeColor = Theme.Dim, Location = new Point(24, 68), Size = new Size(530, 46) };
            WindowChrome.EnableDrag(this, false, title, detail);
            domain = new TextBox { Text = new Uri(current).GetLeftPart(UriPartial.Authority), Font = Theme.Body,
                BackColor = Theme.Panel, ForeColor = Theme.Text, Location = new Point(24, 130), Size = new Size(530, 28), AccessibleName = "Ocean Drive domain" };
            error = new Label { Text = problem, Font = Theme.Small, ForeColor = Theme.Dim, Location = new Point(24, 172), Size = new Size(530, 62) };
            Button retry = Theme.Button("Save domain & retry", true);
            retry.Location = new Point(344, 263); retry.Size = new Size(210, 40);
            string channel = current != null && current.EndsWith("/updates/beta.json", StringComparison.OrdinalIgnoreCase)
                ? Updates.ChannelBeta : Updates.ChannelStable;
            retry.Click += delegate
            {
                try { Feed = Updates.DomainFeed(domain.Text, channel); DialogResult = DialogResult.OK; }
                catch (Exception e) { error.Text = e.Message; error.ForeColor = Theme.Accent; }
            };
            Button cancel = Theme.Button("Keep playing", false);
            cancel.Location = new Point(24, 263); cancel.Size = new Size(138, 40); cancel.DialogResult = DialogResult.Cancel;
            Button follow = Theme.Button("Follow SpaYco on X", false);
            follow.Location = new Point(174, 263); follow.Size = new Size(158, 40);
            follow.Click += delegate { Process.Start(new ProcessStartInfo("https://x.com/SpaYco") { UseShellExecute = true }); };
            Controls.AddRange(new Control[] { title, detail, domain, error, retry, cancel, follow });
            AcceptButton = retry; CancelButton = cancel;
        }
    }

    static class SupportLogs
    {
        public const int MaxZip = 8 * 1024 * 1024;

        public static string Redact(string text)
        {
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (profile.Length > 0) text = Regex.Replace(text, Regex.Escape(profile), "%USERPROFILE%", RegexOptions.IgnoreCase);
            text = Regex.Replace(text, @"(?i)[a-z]:[\\/]+Users[\\/]+[^\\/\s""<>]+", "%USERPROFILE%");
            text = Regex.Replace(text, @"(?i)/(?:home|Users)/[^/\s""<>]+", "%USERPROFILE%");
            return Regex.Replace(text, @"(?im)\b(password|passwd|authorization|api[_-]?key|access[_-]?token|token|secret(?:[_-]?key)?|client[_-]?secret)\b\s*[:=]\s*[^\r\n]+", "$1=[redacted]");
        }

        static string Tail(string file, int limit)
        {
            using (FileStream input = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                long length = input.Length;
                int count = (int)Math.Min(length, limit);
                input.Seek(length - count, SeekOrigin.Begin);
                byte[] data = new byte[count];
                int read = 0, got;
                while (read < count && (got = input.Read(data, read, count - read)) > 0) read += got;
                string value = Encoding.UTF8.GetString(data, 0, read);
                if (length > count) { int next = value.IndexOf('\n'); value = next >= 0 ? value.Substring(next + 1) : ""; }
                return Redact(value);
            }
        }

        static void Entry(ZipArchive zip, string name, string text)
        {
            int limit = name == "game.log" ? 32 * 1024 * 1024 : name == "prepare.log" ? 2 * 1024 * 1024 : 16384;
            byte[] encoded = Encoding.UTF8.GetBytes(text);
            if (encoded.Length > limit)
            {
                text = Encoding.UTF8.GetString(encoded, encoded.Length - limit, limit);
                int newline = text.IndexOf('\n'); text = newline >= 0 ? text.Substring(newline + 1) : "";
            }
            using (StreamWriter writer = new StreamWriter(zip.CreateEntry(name, CompressionLevel.Optimal).Open(), new UTF8Encoding(false))) writer.Write(text);
        }

        public static byte[] Bundle(string gameLog, string notes, Card card)
        {
            using (MemoryStream memory = new MemoryStream())
            {
                using (ZipArchive zip = new ZipArchive(memory, ZipArchiveMode.Create, true))
                {
                    Entry(zip, "game.log", Tail(gameLog, 32 * 1024 * 1024));
                    string prepare = Path.Combine(Store.LogDir, "prepare.log");
                    if (File.Exists(prepare)) Entry(zip, "prepare.log", Tail(prepare, 2 * 1024 * 1024));
                    Entry(zip, "report.txt", "Ocean Drive " + Updates.Version + "\nWindows: " + Environment.OSVersion.Version +
                        "\nGPU: " + card.Name + "\n\nPlayer notes:\n" + Redact(notes));
                }
                if (memory.Length > MaxZip) throw new IOException("The compressed logs exceed 8 MB. Choose a smaller log or try again after a new run.");
                return memory.ToArray();
            }
        }

        public static string Upload(string origin, byte[] data)
        {
            Uri endpoint = Updates.Https(origin + "/api/logs");
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            HttpWebRequest request = (HttpWebRequest)WebRequest.Create(endpoint);
            request.Method = "POST"; request.AllowAutoRedirect = false; request.ContentType = "application/zip";
            request.ContentLength = data.Length; request.Timeout = 60000; request.ReadWriteTimeout = 60000;
            using (Stream output = request.GetRequestStream()) output.Write(data, 0, data.Length);
            try
            {
                using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
                using (StreamReader reader = new StreamReader(response.GetResponseStream()))
                {
                    JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = 4096 };
                    char[] body = new char[4097]; int read = reader.ReadBlock(body, 0, body.Length);
                    if (read > 4096) throw new InvalidDataException("The report response was too large.");
                    Dictionary<string, object> result = json.Deserialize<Dictionary<string, object>>(new string(body, 0, read));
                    object id;
                    if (!result.TryGetValue("id", out id) || !Regex.IsMatch(Convert.ToString(id), "\\A[a-f0-9]{32}\\z"))
                        throw new InvalidDataException("The server did not return a valid report ID.");
                    return Convert.ToString(id);
                }
            }
            catch (WebException error)
            {
                HttpWebResponse response = error.Response as HttpWebResponse;
                if (response != null)
                {
                    int status = (int)response.StatusCode; response.Close();
                    if (status == 507) throw new IOException("The support storage is full. Please try again later.");
                    if (status == 429) throw new IOException("Too many reports were sent recently. Please try again in an hour.");
                    if (status == 413) throw new IOException("The report is too large for the support server.");
                }
                throw;
            }
        }
    }

    class UploadLogsForm : ScaledForm
    {
        readonly Store store;
        readonly Card card;
        readonly ComboBox files;
        readonly TextBox notes;
        readonly Label status;
        readonly Button upload;
        readonly List<string> paths = new List<string>();
        bool busy;

        public UploadLogsForm(Store store, Card card)
        {
            this.store = store; this.card = card;
            Text = "Send diagnostic logs"; Theme.StyleWindow(this); BackColor = Theme.Back;
            ClientSize = new Size(620, 470);
            WindowChrome.AttachDialogChrome(this, false, delegate { Close(); });
            StartPosition = FormStartPosition.CenterParent;
            Label heading = Theme.Label("Help improve Ocean Drive", Theme.Head, Theme.Text);
            heading.Location = new Point(24, 22);
            heading.MaximumSize = new Size(535, 0);
            Label description = new Label { Text = "Choose a run and describe the problem. Only the selected log, preparation\nlog, launcher version, Windows version and GPU name are sent.",
                Font = Theme.Body, ForeColor = Theme.Dim, Location = new Point(24, 65), Size = new Size(572, 48) };
            WindowChrome.EnableDrag(this, false, heading, description);
            files = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Location = new Point(24, 126), Width = 572,
                Font = Theme.Body, BackColor = Theme.Panel, ForeColor = Theme.Text, AccessibleName = "Game run to report" };
            if (Directory.Exists(Store.LogDir))
            {
                string[] found = Directory.GetFiles(Store.LogDir, "ocean-drive-*.log");
                Array.Sort(found, delegate(string a, string b) { return File.GetLastWriteTimeUtc(b).CompareTo(File.GetLastWriteTimeUtc(a)); });
                foreach (string path in found) { paths.Add(path); files.Items.Add(Path.GetFileName(path)); }
            }
            if (files.Items.Count > 0) files.SelectedIndex = 0;
            notes = new TextBox { Multiline = true, MaxLength = 1500, ScrollBars = ScrollBars.Vertical, Location = new Point(24, 175),
                Size = new Size(572, 95), Font = Theme.Body, BackColor = Theme.Panel, ForeColor = Theme.Text,
                AccessibleName = "What happened in the game" };
            Label consent = new Label { Text = "Common personal paths and secret fields are redacted. No game files are\nuploaded. Clicking Send logs sends this report to " + Updates.Origin(store) + ".",
                Font = Theme.Small, ForeColor = Theme.Dim, Location = new Point(24, 286), Size = new Size(572, 56) };
            status = new Label { Text = paths.Count == 0 ? "No game-run logs found yet. Run the game once to create one." : "Reports are private to the server operator. Keep the report ID for follow-up.",
                Font = Theme.Small, ForeColor = Theme.Dim, Location = new Point(24, 346), Size = new Size(572, 44) };
            upload = Theme.Button("Send logs", true); upload.Location = new Point(426, 406); upload.Size = new Size(170, 40); upload.Enabled = paths.Count > 0;
            upload.Click += delegate { Send(); };
            Button close = Theme.Button("Close", false); close.Location = new Point(24, 406); close.Size = new Size(100, 40); close.Click += delegate { Close(); };
            Controls.AddRange(new Control[] { heading, description, files, notes, consent, status, upload, close });
            FormClosing += delegate(object sender, FormClosingEventArgs e) { if (busy) { e.Cancel = true; status.Text = "Please wait for the report to finish sending."; } };
        }

        void Send()
        {
            if (busy || files.SelectedIndex < 0) return;
            string file = paths[files.SelectedIndex], comment = notes.Text, origin = Updates.Origin(store);
            busy = true; upload.Enabled = false; files.Enabled = false; notes.Enabled = false;
            status.Text = "Preparing and sending the selected logs...";
            ThreadPool.QueueUserWorkItem(delegate
            {
                string message;
                bool success = false;
                try { message = "Report sent. ID: " + SupportLogs.Upload(origin, SupportLogs.Bundle(file, comment, card)); success = true; }
                catch (Exception error) { message = "Could not send the report: " + error.Message; }
                try { BeginInvoke(new Action(delegate { busy = false; upload.Enabled = !success; files.Enabled = true; notes.Enabled = true; status.Text = message; })); }
                catch (InvalidOperationException) { }
            });
        }
    }
}
