// Kerosene mod menu / trainer manager (ACDevkit/Kerosene).
// Installs, toggles, uninstalls, and auto-updates Kerosene from GitHub Releases into %LOCALAPPDATA%\victory\mods.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Collections;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Reflection;
using System.Web.Script.Serialization;

namespace OceanDrive
{
    class KeroseneRelease
    {
        public string Tag;
        public string Name;
        public string Notes;
        public string AssetName;
        public string DownloadUrl;
        public long Size;
    }

    static class KeroseneManager
    {
        const string LatestApiUrl = "https://api.github.com/repos/ACDevkit/Kerosene/releases/latest";
        const long MaxZipBytes = 64L * 1024 * 1024;
        public const string RepoUrl = "https://github.com/ACDevkit/Kerosene";
        public const string SiteUrl = "https://kerosene.gg";

        public static string ModsDir
        {
            get
            {
                return Path.Combine(
                    Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "victory"),
                    "mods");
            }
        }

        public static string AsiPath { get { return Path.Combine(ModsDir, "Kerosene.asi"); } }
        public static string DisabledAsiPath { get { return Path.Combine(ModsDir, "Kerosene.asi.disabled"); } }
        public static string HookPath { get { return Path.Combine(ModsDir, "ViceHook.dll"); } }
        public static string DataDir { get { return Path.Combine(ModsDir, "Kerosene"); } }

        public static bool IsInstalled()
        {
            return File.Exists(AsiPath) || File.Exists(DisabledAsiPath);
        }

        public static bool IsEnabled()
        {
            return File.Exists(AsiPath);
        }

        public static void SetEnabled(bool enable)
        {
            if (enable)
            {
                if (File.Exists(DisabledAsiPath))
                {
                    if (File.Exists(AsiPath)) File.Delete(DisabledAsiPath);
                    else File.Move(DisabledAsiPath, AsiPath);
                }
            }
            else
            {
                if (File.Exists(AsiPath))
                {
                    if (File.Exists(DisabledAsiPath)) File.Delete(DisabledAsiPath);
                    File.Move(AsiPath, DisabledAsiPath);
                }
            }
        }

        public static string InstalledVersion(Store store)
        {
            if (!IsInstalled()) return "";
            string v = store.Get("kerosene_version", "");
            return v.Length > 0 ? v : "installed";
        }

        public static bool IsNewerRelease(string currentTag, string remoteTag)
        {
            if (string.IsNullOrEmpty(remoteTag)) return false;
            if (string.IsNullOrEmpty(currentTag)) return true;
            return !string.Equals(currentTag.Trim(), remoteTag.Trim(), StringComparison.OrdinalIgnoreCase);
        }

        public static Image LoadLogo()
        {
            try
            {
                using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("OceanDrive.KeroseneLogo"))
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

        public static KeroseneRelease CheckLatest()
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            HttpWebRequest request = (HttpWebRequest)WebRequest.Create(Updates.Https(LatestApiUrl));
            request.UserAgent = "OceanDrive/" + Updates.Version;
            request.Accept = "application/vnd.github+json";
            request.Timeout = 15000;
            request.ReadWriteTimeout = 20000;

            string jsonText;
            using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
            using (Stream stream = response.GetResponseStream())
            using (StreamReader reader = new StreamReader(stream))
            {
                jsonText = reader.ReadToEnd();
            }

            JavaScriptSerializer serializer = new JavaScriptSerializer { MaxJsonLength = 524288 };
            Dictionary<string, object> root = serializer.Deserialize<Dictionary<string, object>>(jsonText);
            if (root == null) throw new InvalidDataException("Empty response from GitHub Releases API.");

            string tag = root.ContainsKey("tag_name") ? Convert.ToString(root["tag_name"]) : "";
            string name = root.ContainsKey("name") ? Convert.ToString(root["name"]) : tag;
            string notes = root.ContainsKey("body") ? Convert.ToString(root["body"]) : "";

            KeroseneRelease release = new KeroseneRelease
            {
                Tag = tag,
                Name = name,
                Notes = notes
            };

            object assetsObj;
            if (root.TryGetValue("assets", out assetsObj) && assetsObj is IEnumerable)
            {
                foreach (object item in (IEnumerable)assetsObj)
                {
                    Dictionary<string, object> asset = item as Dictionary<string, object>;
                    if (asset == null) continue;
                    string assetName = asset.ContainsKey("name") ? Convert.ToString(asset["name"]) : "";
                    if (!assetName.EndsWith("-victory-darner.zip", StringComparison.OrdinalIgnoreCase)) continue;

                    string dlUrl = asset.ContainsKey("browser_download_url") ? Convert.ToString(asset["browser_download_url"]) : "";
                    long size = asset.ContainsKey("size") ? Convert.ToInt64(asset["size"]) : 0L;
                    Updates.Https(dlUrl);
                    release.AssetName = assetName;
                    release.DownloadUrl = dlUrl;
                    release.Size = size;
                    break;
                }
            }

            if (string.IsNullOrEmpty(release.DownloadUrl))
                throw new InvalidDataException("No Kerosene VIctory package (*-victory-darner.zip) found in the latest release.");

            return release;
        }

        public static void DownloadAndInstall(KeroseneRelease release, bool enableAfter, Action<int> onProgress)
        {
            if (release == null || string.IsNullOrEmpty(release.DownloadUrl))
                throw new InvalidOperationException("No Kerosene release selected.");

            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            string tmpZip = Path.Combine(Path.GetTempPath(), "OceanDrive-Kerosene-" + Guid.NewGuid().ToString("N") + ".zip");
            try
            {
                HttpWebRequest request = (HttpWebRequest)WebRequest.Create(Updates.Https(release.DownloadUrl));
                request.UserAgent = "OceanDrive/" + Updates.Version;
                request.AllowAutoRedirect = true;
                request.Timeout = 30000;
                request.ReadWriteTimeout = 30000;

                using (HttpWebResponse response = (HttpWebResponse)request.GetResponse())
                {
                    Updates.Https(response.ResponseUri.AbsoluteUri);
                    long total = response.ContentLength > 0 ? response.ContentLength : release.Size;
                    if (total > MaxZipBytes)
                        throw new InvalidDataException("Kerosene archive exceeds safety size limit.");

                    using (Stream src = response.GetResponseStream())
                    using (FileStream dst = File.Create(tmpZip))
                    {
                        byte[] buf = new byte[32768];
                        long readTotal = 0;
                        int lastPercent = -1;
                        int n;
                        while ((n = src.Read(buf, 0, buf.Length)) > 0)
                        {
                            readTotal += n;
                            if (readTotal > MaxZipBytes)
                                throw new InvalidDataException("Kerosene download exceeds safety size limit.");
                            dst.Write(buf, 0, n);
                            if (onProgress != null && total > 0)
                            {
                                int pct = (int)Math.Min(100, readTotal * 100 / total);
                                if (pct != lastPercent) { lastPercent = pct; onProgress(pct); }
                            }
                        }
                    }
                }

                Directory.CreateDirectory(ModsDir);
                // Keep only one copy of Kerosene.asi to prevent duplicate menu loading.
                if (File.Exists(AsiPath)) File.Delete(AsiPath);
                if (File.Exists(DisabledAsiPath)) File.Delete(DisabledAsiPath);

                string modsPrefix = Path.GetFullPath(ModsDir).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
                using (ZipArchive archive = ZipFile.OpenRead(tmpZip))
                {
                    foreach (ZipArchiveEntry entry in archive.Entries)
                    {
                        if (string.IsNullOrEmpty(entry.Name)) continue;
                        string norm = entry.FullName.Replace('\\', '/').TrimStart('/');
                        string rel = null;
                        if (norm.StartsWith("mods/", StringComparison.OrdinalIgnoreCase))
                        {
                            rel = norm.Substring(5);
                        }
                        else if (norm.Equals("Kerosene.asi", StringComparison.OrdinalIgnoreCase)
                            || norm.Equals("ViceHook.dll", StringComparison.OrdinalIgnoreCase)
                            || norm.StartsWith("Kerosene/", StringComparison.OrdinalIgnoreCase))
                        {
                            rel = norm;
                        }
                        if (string.IsNullOrEmpty(rel)) continue;

                        string target = Path.GetFullPath(Path.Combine(ModsDir, rel.Replace('/', Path.DirectorySeparatorChar)));
                        if (!target.StartsWith(modsPrefix, StringComparison.OrdinalIgnoreCase))
                            throw new InvalidDataException("Unsafe archive path: " + entry.FullName);

                        Directory.CreateDirectory(Path.GetDirectoryName(target));
                        using (Stream inStream = entry.Open())
                        using (FileStream outStream = File.Create(target))
                        {
                            inStream.CopyTo(outStream);
                        }
                    }
                }

                if (!File.Exists(AsiPath))
                    throw new InvalidDataException("Downloaded archive did not contain mods/Kerosene.asi.");

                SetEnabled(enableAfter);
            }
            finally
            {
                try { if (File.Exists(tmpZip)) File.Delete(tmpZip); }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }

        public static void Uninstall(Store store)
        {
            if (File.Exists(AsiPath)) File.Delete(AsiPath);
            if (File.Exists(DisabledAsiPath)) File.Delete(DisabledAsiPath);
            if (File.Exists(HookPath)) File.Delete(HookPath);
            if (Directory.Exists(DataDir)) Directory.Delete(DataDir, true);
            store.Set("kerosene_version", "");
            store.Save();
        }
    }
}
