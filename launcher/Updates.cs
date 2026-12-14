// Portable, provider-independent release updates. No credentials belong in the feed.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace OceanDrive
{
    class ReleaseUpdate
    {
        public string version { get; set; }
        public string url { get; set; }
        public string sha256 { get; set; }
        public long size { get; set; }
        public string notes { get; set; }
        public string signature { get; set; }
    }

    class UpdatePlan
    {
        public int process { get; set; }
        public long started { get; set; }
        public string target { get; set; }
        public string stage { get; set; }
        public string backup { get; set; }
    }

    static class Updates
    {
        public const string DefaultFeed = "https://oceanport.site/updates/stable.json";
        public const string ChannelStable = "stable";
        public const string ChannelBeta = "beta";
        const long MaxArchive = 512L * 1024 * 1024;
        const long MaxExpanded = 1536L * 1024 * 1024;
        static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 65536 };
        public static string Version { get { return Assembly.GetExecutingAssembly().GetName().Version.ToString(3); } }

        public static string NormalizeChannel(string channel)
        {
            return string.Equals((channel ?? "").Trim(), ChannelBeta, StringComparison.OrdinalIgnoreCase) ? ChannelBeta : ChannelStable;
        }

        public static string CurrentChannel(Store store)
        {
            string saved = store.Get("update_channel", "");
            if (saved.Length > 0) return NormalizeChannel(saved);
            string feed = store.Get("update_feed", DefaultFeed);
            return feed.EndsWith("/updates/beta.json", StringComparison.OrdinalIgnoreCase) ? ChannelBeta : ChannelStable;
        }

        public static string FeedForChannel(string feed, string channel)
        {
            string normalized = NormalizeChannel(channel);
            string value = (feed ?? "").Trim();
            if (value.Length == 0) value = DefaultFeed;
            Uri uri;
            if (!Uri.TryCreate(value, UriKind.Absolute, out uri) || uri.Scheme != Uri.UriSchemeHttps || uri.UserInfo.Length > 0)
                return Https(DefaultFeed).GetLeftPart(UriPartial.Authority) + "/updates/" + normalized + ".json";
            if (uri.AbsolutePath == "/" ||
                string.Equals(uri.AbsolutePath, "/updates/stable.json", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(uri.AbsolutePath, "/updates/beta.json", StringComparison.OrdinalIgnoreCase))
                return uri.GetLeftPart(UriPartial.Authority) + "/updates/" + normalized + ".json";
            return value;
        }

        public static Uri Https(string value)
        {
            Uri uri;
            if (!Uri.TryCreate(value, UriKind.Absolute, out uri) || uri.Scheme != Uri.UriSchemeHttps || uri.UserInfo.Length > 0)
                throw new InvalidDataException("Use a public HTTPS address without a username or password.");
            return uri;
        }

        public static string DomainFeed(string domain, string channel)
        {
            string value = domain.Trim();
            if (value.IndexOf("://", StringComparison.Ordinal) < 0) value = "https://" + value;
            Uri uri = Https(value);
            if (uri.Query.Length > 0 || uri.Fragment.Length > 0 ||
                (uri.AbsolutePath != "/" &&
                 !string.Equals(uri.AbsolutePath, "/updates/stable.json", StringComparison.OrdinalIgnoreCase) &&
                 !string.Equals(uri.AbsolutePath, "/updates/beta.json", StringComparison.OrdinalIgnoreCase)))
                throw new InvalidDataException("Enter only the domain, such as oceanport.site.");
            return uri.GetLeftPart(UriPartial.Authority) + "/updates/" + NormalizeChannel(channel) + ".json";
        }

        public static string DomainFeed(string domain)
        {
            return DomainFeed(domain, ChannelStable);
        }

        public static string Origin(Store store)
        {
            return Https(CurrentFeed(store)).GetLeftPart(UriPartial.Authority);
        }

        public static string CurrentFeed(Store store)
        {
            string feed = store.Get("update_feed", DefaultFeed);
            if (feed == "https://vps-3a0340d4.vps.ovh.ca/updates/stable.json" ||
                feed == "https://codeberg.org/SpaYco/OceanDrive/raw/branch/main/updates/stable.json")
                feed = DefaultFeed;
            return FeedForChannel(feed, CurrentChannel(store));
        }

        public static byte[] SigningPayload(ReleaseUpdate release)
        {
            return Encoding.UTF8.GetBytes("OceanDrive release v1\n" + release.version + "\n" + release.sha256.ToLowerInvariant() + "\n" +
                release.size.ToString(System.Globalization.CultureInfo.InvariantCulture) + "\n" + Https(release.url).AbsolutePath + "\n" +
                (release.notes ?? "").Replace("\r\n", "\n"));
        }

        public static void VerifySignature(ReleaseUpdate release)
        {
            try
            {
                using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("OceanDrive.UpdatePublicKey"))
                using (StreamReader reader = new StreamReader(stream))
                using (RSACryptoServiceProvider rsa = new RSACryptoServiceProvider())
                {
                    rsa.PersistKeyInCsp = false;
                    rsa.FromXmlString(reader.ReadToEnd());
                    if (!rsa.VerifyData(SigningPayload(release), CryptoConfig.MapNameToOID("SHA256"), Convert.FromBase64String(release.signature ?? "")))
                        throw new CryptographicException();
                }
            }
            catch (Exception error)
            {
                if (!(error is CryptographicException) && !(error is FormatException)) throw;
                throw new InvalidDataException("This release is not signed by Ocean Drive's trusted publisher. It will not be installed.", error);
            }
        }

        static HttpWebResponse Open(string address)
        {
            return Open(address, 0);
        }

        static HttpWebResponse Open(string address, long rangeFrom)
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            Uri next = Https(address);
            for (int i = 0; i < 6; i++)
            {
                HttpWebRequest request = (HttpWebRequest)WebRequest.Create(next);
                request.AllowAutoRedirect = false;
                request.UserAgent = "OceanDrive/" + Version;
                request.Timeout = 20000;
                request.ReadWriteTimeout = 45000;
                if (rangeFrom > 0) request.AddRange(rangeFrom);
                HttpWebResponse response = (HttpWebResponse)request.GetResponse();
                int code = (int)response.StatusCode;
                if (code < 300 || code > 399) return response;
                string location = response.Headers["Location"];
                response.Close();
                if (string.IsNullOrEmpty(location)) throw new InvalidDataException("The update server returned an empty redirect.");
                next = Https(new Uri(next, location).AbsoluteUri);
            }
            throw new InvalidDataException("The update server redirected too many times.");
        }

        public static ReleaseUpdate Check(string feed)
        {
            using (HttpWebResponse response = Open(feed))
            using (Stream stream = response.GetResponseStream())
            using (MemoryStream body = new MemoryStream())
            {
                CopyLimited(stream, body, 65536, null);
                ReleaseUpdate release = Json.Deserialize<ReleaseUpdate>(Encoding.UTF8.GetString(body.ToArray()));
                System.Version parsed;
                if (release == null || !System.Version.TryParse(release.version, out parsed) || parsed.Build < 0)
                    throw new InvalidDataException("The feed needs a version such as 0.1.3.");
                Https(release.url);
                if (!Regex.IsMatch(release.sha256 ?? "", "\\A[0-9a-fA-F]{64}\\z") || release.size <= 0 || release.size > MaxArchive)
                    throw new InvalidDataException("The feed needs the release ZIP's SHA-256 and size (up to 512 MB).");
                VerifySignature(release);
                release.url = Https(feed).GetLeftPart(UriPartial.Authority) + Https(release.url).PathAndQuery;
                return release;
            }
        }

        static void CopyLimited(Stream input, Stream output, long limit, Action<long> progress)
        {
            byte[] buffer = new byte[65536];
            long total = 0;
            int read;
            while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
            {
                total += read;
                if (total > limit) throw new InvalidDataException("The download is larger than expected.");
                output.Write(buffer, 0, read);
                if (progress != null) progress(total);
            }
        }

        static string Hash(string file)
        {
            using (SHA256 hash = SHA256.Create())
            using (Stream input = File.OpenRead(file))
                return BitConverter.ToString(hash.ComputeHash(input)).Replace("-", "").ToLowerInvariant();
        }

        // Update files are confined to our own portable package, never the selected game folder.
        static string Relative(string name)
        {
            name = name.Replace('\\', '/');
            if (name.Length == 0 || name.StartsWith("/") || name.IndexOf(':') >= 0)
                throw new InvalidDataException("The release contains an absolute path.");
            foreach (string part in name.Split('/'))
                if (part.Length == 0 || part == "." || part == ".." || part.TrimEnd(' ', '.') != part ||
                    part.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 ||
                    Regex.IsMatch(part, "\\A(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\\.|$)", RegexOptions.IgnoreCase))
                    throw new InvalidDataException("The release contains an unsafe file path.");
            return name.Replace('/', Path.DirectorySeparatorChar);
        }

        public static void Extract(string archive, string stage)
        {
            Directory.CreateDirectory(stage);
            HashSet<string> names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            long total = 0;
            using (ZipArchive zip = ZipFile.OpenRead(archive))
            {
                if (zip.Entries.Count > 4096) throw new InvalidDataException("The release has too many files.");
                foreach (ZipArchiveEntry entry in zip.Entries)
                {
                    if (entry.FullName.EndsWith("/")) continue;
                    string relative = Relative(entry.FullName);
                    if (!names.Add(relative) || ((entry.ExternalAttributes >> 16) & 0xF000) == 0xA000)
                        throw new InvalidDataException("The release contains duplicate paths or symbolic links.");
                    total += entry.Length;
                    if (total > MaxExpanded) throw new InvalidDataException("The expanded release is too large.");
                    string destination = Path.Combine(stage, relative);
                    Directory.CreateDirectory(Path.GetDirectoryName(destination));
                    using (Stream input = entry.Open())
                    using (Stream output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write))
                        CopyLimited(input, output, entry.Length, null);
                }
            }
            ValidateStage(stage);
        }

        static readonly string[] ShaderReplaceFolders = new string[] { "shader-replace", "D3D12\\shader-replace" };

        static Dictionary<string, string> ParseChecksums(string sums)
        {
            if (!File.Exists(sums) || new FileInfo(sums).Length > 1024 * 1024)
                throw new InvalidDataException("The release is missing its checksum list.");
            Dictionary<string, string> expected = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string line in File.ReadAllLines(sums, Encoding.UTF8))
            {
                Match m = Regex.Match(line, "\\A([0-9a-fA-F]{64})  (.+)\\z");
                if (!m.Success) throw new InvalidDataException("The release checksum list is invalid.");
                string name = Relative(m.Groups[2].Value);
                if (expected.ContainsKey(name)) throw new InvalidDataException("The release checksum list contains duplicates.");
                expected.Add(name, m.Groups[1].Value);
            }
            return expected;
        }

        public static string[] ValidateStage(string stage)
        {
            Dictionary<string, string> expected = ParseChecksums(Path.Combine(stage, "SHA256SUMS.txt"));
            string[] files = Directory.GetFiles(stage, "*", SearchOption.AllDirectories);
            if (files.Length != expected.Count + 1) throw new InvalidDataException("The release's files do not match its checksum list.");
            foreach (string file in files)
            {
                string name = Relative(file.Substring(stage.Length + 1));
                if (name == "SHA256SUMS.txt") continue;
                string wanted;
                if (!expected.TryGetValue(name, out wanted) || !string.Equals(Hash(file), wanted, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("A release file failed verification: " + name);
            }
            foreach (string required in new string[] { "OceanDrive.exe", "victory.exe", "D3D12\\D3D12Core.dll", "streamline\\bin\\x64\\sl.interposer.dll" })
                if (!File.Exists(Path.Combine(stage, required))) throw new InvalidDataException("The release is incomplete: " + required);
            if (!Directory.Exists(Path.Combine(stage, "shader-replace")) &&
                !Directory.Exists(Path.Combine(Path.Combine(stage, "D3D12"), "shader-replace")))
                throw new InvalidDataException("The release is incomplete: shader-replace");
            return files;
        }

        static bool IsMatchingRangeHeader(string contentRange, long offset)
        {
            if (string.IsNullOrEmpty(contentRange)) return true;
            return contentRange.Trim().StartsWith("bytes " + offset.ToString(System.Globalization.CultureInfo.InvariantCulture) + "-", StringComparison.OrdinalIgnoreCase);
        }

        static void SleepWithCancel(int totalMs, long offset, Action<long> progress)
        {
            int remaining = totalMs;
            while (remaining > 0)
            {
                int slice = Math.Min(250, remaining);
                Thread.Sleep(slice);
                remaining -= slice;
                if (progress != null) progress(offset);
            }
        }

        static void TryDeleteFile(string path)
        {
            try
            {
                if (File.Exists(path) && !IsSymbolicLinkOrJunction(path))
                    File.Delete(path);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        static void TryDeleteDirectory(string path)
        {
            try
            {
                if (Directory.Exists(path) && !IsSymbolicLinkOrJunction(path))
                    Directory.Delete(path, true);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        public static int CleanupOldUpdateFolders()
        {
            return CleanupOldUpdateFolders(null);
        }

        static int CleanupOldUpdateFolders(string keepFolder)
        {
            return CleanupOldUpdateFoldersIn(Path.Combine(Store.Dir, "updates"), keepFolder);
        }

        static int CleanupOldUpdateFoldersIn(string updatesRoot, string keepFolder)
        {
            if (string.IsNullOrEmpty(updatesRoot) || !Directory.Exists(updatesRoot) || IsSymbolicLinkOrJunction(updatesRoot))
                return 0;

            string currentExeDir = null;
            try
            {
                currentExeDir = Path.GetDirectoryName(Path.GetFullPath(Application.ExecutablePath));
                if (currentExeDir != null) currentExeDir = currentExeDir.TrimEnd(Path.DirectorySeparatorChar);
            }
            catch (Exception) { }

            string keepFull = null;
            if (!string.IsNullOrEmpty(keepFolder))
                keepFull = Path.GetFullPath(keepFolder).TrimEnd(Path.DirectorySeparatorChar);

            int removed = 0;
            foreach (string dir in Directory.GetDirectories(updatesRoot))
            {
                string name = Path.GetFileName(dir);
                if (!Regex.IsMatch(name ?? "", "\\A[0-9a-fA-F]{32}\\z")) continue;
                if (IsSymbolicLinkOrJunction(dir)) continue;
                string fullDir = Path.GetFullPath(dir).TrimEnd(Path.DirectorySeparatorChar);
                if (keepFull != null && string.Equals(fullDir, keepFull, StringComparison.OrdinalIgnoreCase)) continue;
                if (currentExeDir != null && string.Equals(fullDir, currentExeDir, StringComparison.OrdinalIgnoreCase)) continue;
                TryDeleteDirectory(fullDir);
                if (!Directory.Exists(fullDir)) removed++;
            }

            DateTime staleCutoff = DateTime.UtcNow.AddDays(-3);
            foreach (string file in Directory.GetFiles(updatesRoot, "partial-*.zip"))
            {
                try
                {
                    if (!IsSymbolicLinkOrJunction(file) && File.GetLastWriteTimeUtc(file) < staleCutoff)
                        TryDeleteFile(file);
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
            return removed;
        }

        static void DownloadArchive(ReleaseUpdate release, string partialPath, Action<long> progress)
        {
            if (IsSymbolicLinkOrJunction(partialPath))
                throw new IOException("Refusing to write update archive through a symbolic link.");

            const int MaxConsecutiveFailures = 12;
            long offset = 0;
            if (File.Exists(partialPath))
            {
                long existing = new FileInfo(partialPath).Length;
                if (existing > release.size)
                    TryDeleteFile(partialPath);
                else if (existing > 0)
                    offset = existing;
            }
            if (offset > 0 && progress != null)
                progress(offset);

            byte[] buffer = new byte[65536];
            int failures = 0;
            Exception lastError = null;
            while (offset < release.size)
            {
                long sessionBytes = 0;
                HttpWebResponse response = null;
                try
                {
                    response = Open(release.url, offset);
                    bool resumeAppend = offset > 0 &&
                        response.StatusCode == HttpStatusCode.PartialContent &&
                        IsMatchingRangeHeader(response.Headers["Content-Range"], offset);
                    if (offset > 0 && !resumeAppend)
                    {
                        TryDeleteFile(partialPath);
                        offset = 0;
                    }
                    FileMode mode = resumeAppend ? FileMode.Append : FileMode.Create;
                    using (Stream input = response.GetResponseStream())
                    using (FileStream output = new FileStream(partialPath, mode, FileAccess.Write, FileShare.None))
                    {
                        int read;
                        while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
                        {
                            offset += read;
                            sessionBytes += read;
                            if (offset > release.size)
                            {
                                TryDeleteFile(partialPath);
                                throw new InvalidDataException("The download is larger than expected.");
                            }
                            output.Write(buffer, 0, read);
                            if (progress != null) progress(offset);
                        }
                        output.Flush();
                    }
                    if (offset >= release.size) break;
                    lastError = new IOException("Connection closed before the download finished.");
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch (InvalidDataException)
                {
                    throw;
                }
                catch (WebException error)
                {
                    HttpWebResponse errResp = error.Response as HttpWebResponse;
                    if (errResp != null)
                    {
                        if (errResp.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable)
                        {
                            TryDeleteFile(partialPath);
                            offset = 0;
                        }
                        errResp.Close();
                    }
                    lastError = error;
                }
                catch (IOException error)
                {
                    lastError = error;
                }
                finally
                {
                    if (response != null) response.Close();
                }

                if (sessionBytes > 0)
                    failures = 0;
                else
                    failures++;

                if (failures >= MaxConsecutiveFailures)
                {
                    long pct = release.size > 0 ? (offset * 100 / release.size) : 0;
                    throw new IOException("Download interrupted at " + pct + "%. Progress has been saved; click Download again to resume.", lastError);
                }
                SleepWithCancel(Math.Min(5000, 1000 * Math.Max(1, failures)), offset, progress);
            }
        }

        public static string Download(ReleaseUpdate release, Action<long> progress)
        {
            string updatesRoot = Path.Combine(Store.Dir, "updates");
            Directory.CreateDirectory(updatesRoot);
            string expectedHash = release.sha256.ToLowerInvariant();
            string partialName = "partial-" + expectedHash + ".zip";
            string partialPath = Path.Combine(updatesRoot, partialName);
            bool hadExistingPartial = File.Exists(partialPath) && new FileInfo(partialPath).Length > 0;

            DownloadArchive(release, partialPath, progress);
            if (new FileInfo(partialPath).Length != release.size ||
                !string.Equals(Hash(partialPath), release.sha256, StringComparison.OrdinalIgnoreCase))
            {
                TryDeleteFile(partialPath);
                if (hadExistingPartial)
                {
                    hadExistingPartial = false;
                    DownloadArchive(release, partialPath, progress);
                }
                if (!File.Exists(partialPath) ||
                    new FileInfo(partialPath).Length != release.size ||
                    !string.Equals(Hash(partialPath), release.sha256, StringComparison.OrdinalIgnoreCase))
                {
                    TryDeleteFile(partialPath);
                    throw new InvalidDataException("The download failed verification. Your installed version is unchanged; try downloading again.");
                }
            }

            CleanupOldUpdateFolders(null);
            string work = Path.Combine(updatesRoot, Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(work);
            string archive = Path.Combine(work, "release.zip");
            try
            {
                File.Move(partialPath, archive);
                foreach (string leftover in Directory.GetFiles(updatesRoot, "partial-*.zip"))
                    TryDeleteFile(leftover);
                string stage = Path.Combine(work, "package");
                Extract(archive, stage);
                if (AssemblyName.GetAssemblyName(Path.Combine(stage, "OceanDrive.exe")).Version != new System.Version(release.version + (release.version.Split('.').Length == 3 ? ".0" : "")))
                    throw new InvalidDataException("The downloaded launcher's version does not match the update feed.");
                return stage;
            }
            catch
            {
                // Only this operation's newly created GUID folder is removed.
                try { Directory.Delete(work, true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                throw;
            }
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct WIN32_FIND_DATA
        {
            public uint dwFileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME ftCreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME ftLastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME ftLastWriteTime;
            public uint nFileSizeHigh;
            public uint nFileSizeLow;
            public uint dwReserved0;
            public uint dwReserved1;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string cFileName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)]
            public string cAlternateFileName;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr FindFirstFileW(string lpFileName, out WIN32_FIND_DATA lpFindFileData);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool FindClose(IntPtr hFindFile);

        static bool IsSymbolicLinkOrJunction(string path)
        {
            if (!File.Exists(path) && !Directory.Exists(path)) return false;
            if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) == 0) return false;
            WIN32_FIND_DATA data;
            string trimmed = path.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            IntPtr handle = FindFirstFileW(trimmed, out data);
            if (handle == new IntPtr(-1)) return true;
            try
            {
                return data.dwReserved0 == 0xA000000Cu || data.dwReserved0 == 0xA0000003u;
            }
            finally
            {
                FindClose(handle);
            }
        }

        static void NoLinks(string root, string destination)
        {
            string at = destination;
            while (at != null)
            {
                if (IsSymbolicLinkOrJunction(at))
                    throw new IOException("Move Ocean Drive to a regular folder before updating; an install path is a symbolic link.");
                if (string.Equals(at, root, StringComparison.OrdinalIgnoreCase)) return;
                at = Path.GetDirectoryName(at);
            }
            throw new IOException("An update path left its installation folder.");
        }

        // stage is the package folder returned by Download, owned by this update operation.
        public static void Discard(string stage)
        {
            Directory.Delete(Path.GetDirectoryName(stage), true);
        }

        public static void Install(string stage, string target)
        {
            using (Process current = Process.GetCurrentProcess())
            {
                string work = Path.GetDirectoryName(stage);
                UpdatePlan plan = new UpdatePlan { process = current.Id, started = current.StartTime.ToUniversalTime().Ticks,
                    target = target, stage = stage, backup = Path.Combine(work, "previous-version") };
                string planPath = Path.Combine(work, "install.json");
                File.WriteAllText(planPath, Json.Serialize(plan), Encoding.UTF8);
                string helper = Path.Combine(work, "OceanDrive.Update.exe");
                File.Copy(Application.ExecutablePath, helper);
                Process.Start(new ProcessStartInfo(helper, "--apply-update \"" + planPath + "\"") { UseShellExecute = false, WorkingDirectory = work });
            }
        }

        static bool HasExpectedShaderInFolder(HashSet<string> expectedFiles, string folder)
        {
            string prefix = folder + Path.DirectorySeparatorChar;
            foreach (string entry in expectedFiles)
                if (entry.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                    return true;
            return false;
        }

        static List<string> FindStaleShaderFiles(string target, HashSet<string> expectedFiles)
        {
            List<string> stale = new List<string>();
            foreach (string folder in ShaderReplaceFolders)
            {
                string dir = Path.Combine(target, folder);
                if (!Directory.Exists(dir)) continue;
                NoLinks(target, dir);
                foreach (string file in Directory.GetFiles(dir, "*", SearchOption.AllDirectories))
                {
                    string name = Relative(file.Substring(target.Length + 1));
                    if (!expectedFiles.Contains(name)) stale.Add(name);
                }
            }
            return stale;
        }

        static void RemoveEmptyDirIfUnused(string target, string folder, HashSet<string> expectedFiles)
        {
            if (HasExpectedShaderInFolder(expectedFiles, folder)) return;
            string dir = Path.Combine(target, folder);
            if (!Directory.Exists(dir) || IsSymbolicLinkOrJunction(dir)) return;
            NoLinks(target, dir);
            string[] subdirs = Directory.GetDirectories(dir, "*", SearchOption.AllDirectories);
            Array.Sort(subdirs, delegate(string a, string b) { return b.Length.CompareTo(a.Length); });
            foreach (string subdir in subdirs)
                if (!IsSymbolicLinkOrJunction(subdir) &&
                    Directory.GetFileSystemEntries(subdir).Length == 0)
                    Directory.Delete(subdir, false);
            if (Directory.GetFileSystemEntries(dir).Length == 0)
                Directory.Delete(dir, false);
        }

        public static int PruneStaleShaderReplacements(string target)
        {
            target = Path.GetFullPath(target).TrimEnd(Path.DirectorySeparatorChar);
            string sums = Path.Combine(target, "SHA256SUMS.txt");
            if (!File.Exists(sums) || IsSymbolicLinkOrJunction(sums)) return 0;
            Dictionary<string, string> expected = ParseChecksums(sums);
            HashSet<string> expectedFiles = new HashSet<string>(expected.Keys, StringComparer.OrdinalIgnoreCase);
            bool anyExpectedShaderFolder = false;
            foreach (string folder in ShaderReplaceFolders)
                if (HasExpectedShaderInFolder(expectedFiles, folder)) { anyExpectedShaderFolder = true; break; }
            if (!anyExpectedShaderFolder) return 0;
            int removed = 0;
            foreach (string name in FindStaleShaderFiles(target, expectedFiles))
            {
                string destination = Path.Combine(target, name);
                NoLinks(target, destination);
                if (File.Exists(destination))
                {
                    File.Delete(destination);
                    removed++;
                }
            }
            foreach (string folder in ShaderReplaceFolders)
                RemoveEmptyDirIfUnused(target, folder, expectedFiles);
            return removed;
        }

        public static void ApplyFiles(string stage, string target, string backupFolder)
        {
            target = Path.GetFullPath(target).TrimEnd(Path.DirectorySeparatorChar);
            List<string> changed = new List<string>();
            HashSet<string> existed = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            bool replacing = false;
            try
            {
                string[] files = ValidateStage(stage);
                HashSet<string> stagedNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (string file in files)
                    stagedNames.Add(Relative(file.Substring(stage.Length + 1)));
                List<string> staleShaders = FindStaleShaderFiles(target, stagedNames);
                // Preflight all destination paths and copy all backups before replacing anything.
                foreach (string file in files)
                {
                    string name = Relative(file.Substring(stage.Length + 1));
                    string destination = Path.Combine(target, name);
                    NoLinks(target, destination);
                    if (File.Exists(destination))
                    {
                        string backup = Path.Combine(backupFolder, name);
                        Directory.CreateDirectory(Path.GetDirectoryName(backup));
                        File.Copy(destination, backup, false);
                        existed.Add(name);
                    }
                }
                foreach (string name in staleShaders)
                {
                    string destination = Path.Combine(target, name);
                    NoLinks(target, destination);
                    string backup = Path.Combine(backupFolder, name);
                    Directory.CreateDirectory(Path.GetDirectoryName(backup));
                    File.Copy(destination, backup, false);
                    existed.Add(name);
                }
                replacing = true;
                foreach (string file in files)
                {
                    string name = Relative(file.Substring(stage.Length + 1));
                    string destination = Path.Combine(target, name);
                    if (string.Equals(name, "streamline\\unlocker\\OptiScaler.ini", StringComparison.OrdinalIgnoreCase) && File.Exists(destination))
                        continue;
                    Directory.CreateDirectory(Path.GetDirectoryName(destination));
                    changed.Add(name);
                    File.Copy(file, destination, true);
                }
                foreach (string name in staleShaders)
                {
                    string destination = Path.Combine(target, name);
                    changed.Add(name);
                    if (File.Exists(destination)) File.Delete(destination);
                }
                foreach (string folder in ShaderReplaceFolders)
                    RemoveEmptyDirIfUnused(target, folder, stagedNames);
            }
            catch (Exception error)
            {
                StringBuilder failures = new StringBuilder();
                if (replacing)
                    for (int i = changed.Count - 1; i >= 0; i--)
                        try
                        {
                            string name = changed[i], destination = Path.Combine(target, name);
                            if (existed.Contains(name))
                            {
                                Directory.CreateDirectory(Path.GetDirectoryName(destination));
                                File.Copy(Path.Combine(backupFolder, name), destination, true);
                            }
                            else if (File.Exists(destination)) File.Delete(destination);
                        }
                        catch (Exception restore) { failures.AppendLine(restore.Message); }
                throw new IOException(error.Message + "\n\n" + (replacing
                    ? failures.Length == 0 ? "The previous files were restored." : "Some files need restoring from " + backupFolder + ":\n" + failures
                    : "Your installed files were not changed."), error);
            }
        }

        public static bool ApplyMode(string[] args)
        {
            if (args.Length != 2 || args[0] != "--apply-update") return false;
            UpdatePlan plan = null;
            bool installed = false;
            try
            {
                string planPath = Path.GetFullPath(args[1]);
                string work = Path.GetDirectoryName(Application.ExecutablePath);
                if (!string.Equals(planPath, Path.Combine(work, "install.json"), StringComparison.OrdinalIgnoreCase))
                    throw new IOException("The update plan is outside the staging folder.");
                plan = Json.Deserialize<UpdatePlan>(File.ReadAllText(planPath, Encoding.UTF8));
                if (plan == null || plan.stage != Path.Combine(work, "package") || plan.backup != Path.Combine(work, "previous-version"))
                    throw new IOException("The update plan has unexpected folders.");
                plan.target = Path.GetFullPath(plan.target).TrimEnd(Path.DirectorySeparatorChar);
                if (!File.Exists(Path.Combine(plan.target, "OceanDrive.exe")) || !File.Exists(Path.Combine(plan.target, "victory.exe")))
                    throw new IOException("The installed Ocean Drive files could not be found.");
                try
                {
                    using (Process parent = Process.GetProcessById(plan.process))
                        if (parent.StartTime.ToUniversalTime().Ticks == plan.started && !parent.WaitForExit(30000))
                            throw new IOException("Close the launcher before installing the update.");
                }
                catch (ArgumentException) { } // Parent has already exited.
                foreach (string name in new string[] { "victory", "victory-diag", "OceanDrive" })
                    foreach (Process process in Process.GetProcessesByName(name))
                        using (process)
                            if (string.Equals(Path.GetDirectoryName(process.MainModule.FileName), plan.target, StringComparison.OrdinalIgnoreCase))
                                throw new IOException("Close the game and other Ocean Drive windows, then try the update again.");
                ApplyFiles(plan.stage, plan.target, plan.backup);
                installed = true;
                TryDeleteDirectory(plan.stage);
                TryDeleteFile(Path.Combine(work, "release.zip"));
                TryDeleteDirectory(plan.backup);
                CleanupOldUpdateFolders(work);
                File.WriteAllText(Path.Combine(work, "result.txt"), "Installed successfully. Previous files: cleaned");
                Process.Start(new ProcessStartInfo(Path.Combine(plan.target, "OceanDrive.exe")) { WorkingDirectory = plan.target });
            }
            catch (Exception error)
            {
                string message = "Update could not finish: " + error.Message +
                    (installed ? "\n\nThe update was installed. Open OceanDrive.exe manually to continue." : "");
                MessageBox.Show(message, Brand.Name + " update", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            return true;
        }
    }
}
