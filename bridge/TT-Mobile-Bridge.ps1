param(
  [int]$Port = 47890,
  [switch]$NoTray
)

$ErrorActionPreference = 'Stop'
$baseDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$toolsDir = Join-Path $baseDir 'tools'
$fwDir = Join-Path $baseDir 'Firmware'
$workDir = Join-Path $baseDir 'work'
New-Item -ItemType Directory -Force -Path $toolsDir | Out-Null
New-Item -ItemType Directory -Force -Path $fwDir | Out-Null
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

$csharpSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.IO.Ports;
using System.Management;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using System.Xml;
using Microsoft.Win32;

namespace TTMobileBridge
{
    public class ToolPaths
    {
        public string adbPath;
        public string fastbootPath;
        public string odin4Path;
        public string odin3Path;
    }

    public class FlashJobState
    {
        public bool running = false;
        public bool done = false;
        public bool pass = false;
        public bool aborted = false;
        public string error = "";
        public int stageIdx = -1;
        public int partIdx = -1;
        public int pct = 0;
        public string speed = "0 MB/s";
        public string stageMsg = "San sang";
        public List<string> logs = new List<string>();
        public Process activeProc = null;
        public string workSubDir = "";
    }

    public class BridgeServer
    {
        private readonly int _port;
        private readonly string _baseDir;
        private readonly string _toolsDir;
        private readonly string _fwDir;
        private readonly string _workDir;
        private readonly string _downloadsDir;
        private readonly string _logPath;
        private string _customSaveDir = "";
        private readonly object _logLock = new object();
        private readonly object _comLock = new object();
        private string _lastDvifPort = "";
        private DateTime _lastDvifTime = DateTime.MinValue;
        private Dictionary<string, string> _lastDvifMap = null;
        private readonly JavaScriptSerializer _json = new JavaScriptSerializer();
        private readonly object _flashLock = new object();
        private FlashJobState _flash = new FlashJobState();
        private readonly object _setupLock = new object();
        private bool _setupRunning = false;
        private string _setupStatus = "idle";
        private TcpListener _listener;
        private volatile bool _stopping = false;

        public BridgeServer(int port, string baseDir)
        {
            _port = port;
            _baseDir = baseDir;
            _toolsDir = Path.Combine(baseDir, "tools");
            _fwDir = Path.Combine(baseDir, "Firmware");
            _workDir = Path.Combine(baseDir, "work");
            _logPath = Path.Combine(baseDir, "bridge.log");
            string prof = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            _downloadsDir = string.IsNullOrEmpty(prof) ? _fwDir : Path.Combine(prof, "Downloads");
            _json.MaxJsonLength = 8 * 1024 * 1024;
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | SecurityProtocolType.Tls11 | SecurityProtocolType.Tls;
        }

        private void LogLine(string msg)
        {
            string line = "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "] " + msg;
            try { Console.WriteLine(line); } catch { }
            lock (_logLock)
            {
                try
                {
                    if (File.Exists(_logPath) && new FileInfo(_logPath).Length > 524288)
                    {
                        File.WriteAllText(_logPath, line + Environment.NewLine, Encoding.UTF8);
                    }
                    else
                    {
                        File.AppendAllText(_logPath, line + Environment.NewLine, Encoding.UTF8);
                    }
                }
                catch { }
            }
        }

        private void TryStopPreviousInstance()
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create("http://127.0.0.1:" + _port + "/api/shutdown");
                req.Method = "POST";
                req.ContentLength = 0;
                req.Timeout = 450;
                req.ReadWriteTimeout = 450;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                {
                }
                Thread.Sleep(350);
            }
            catch { }
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetHandleInformation(IntPtr hObject, uint dwMask, uint dwFlags);

        private const uint HANDLE_FLAG_INHERIT = 1;

        private void DisableHandleInheritance(Socket s)
        {
            if (s == null) return;
            try
            {
                SetHandleInformation(s.Handle, HANDLE_FLAG_INHERIT, 0);
            }
            catch { }
        }

        private bool TryBindListener()
        {
            TcpListener next = new TcpListener(IPAddress.Loopback, _port);
            try
            {
                next.Start();
                DisableHandleInheritance(next.Server);
                _listener = next;
                return true;
            }
            catch
            {
                try { next.Stop(); } catch { }
                throw;
            }
        }

        private void KillPreviousBridgeProcesses()
        {
            int selfPid = Process.GetCurrentProcess().Id;
            try
            {
                ManagementObjectSearcher s = new ManagementObjectSearcher(
                    "SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name = 'powershell.exe'"
                );
                foreach (ManagementObject o in s.Get())
                {
                    try
                    {
                        int pid = Convert.ToInt32(o["ProcessId"]);
                        if (pid == selfPid) continue;
                        string cmd = Convert.ToString(o["CommandLine"] ?? "");
                        if (cmd.IndexOf("TT-Mobile-Bridge.ps1", StringComparison.OrdinalIgnoreCase) < 0) continue;
                        bool hasPortArg = Regex.IsMatch(cmd, @"-Port\s+\d+", RegexOptions.IgnoreCase);
                        bool matchesThisPort = (_port == 47890 && !hasPortArg) ||
                            Regex.IsMatch(cmd, @"-Port\s+" + _port + @"\b", RegexOptions.IgnoreCase);
                        if (!matchesThisPort) continue;
                        using (Process p = Process.GetProcessById(pid))
                        {
                            p.Kill();
                            p.WaitForExit(1500);
                        }
                    }
                    catch { }
                }
            }
            catch { }
        }

        private void KillStaleAdbDaemons()
        {
            try
            {
                Process[] adbs = Process.GetProcessesByName("adb");
                for (int i = 0; i < adbs.Length; i++)
                {
                    try
                    {
                        adbs[i].Kill();
                        adbs[i].WaitForExit(1500);
                    }
                    catch { }
                    finally
                    {
                        try { adbs[i].Dispose(); } catch { }
                    }
                }
            }
            catch { }
        }

        private void StartListenerWithRecovery()
        {
            try
            {
                TryBindListener();
                return;
            }
            catch (SocketException ex)
            {
                if (ex.ErrorCode != 10048) throw;
                LogLine("[WARN] Cong " + _port + " dang bi chiem, dang don tien trinh Bridge cu...");
                KillPreviousBridgeProcesses();
                Thread.Sleep(400);
            }

            try
            {
                TryBindListener();
                return;
            }
            catch (SocketException ex2)
            {
                if (ex2.ErrorCode != 10048) throw;
                LogLine("[WARN] Phat hien socket treo (co the do adb.exe tu ban cu giu cong " + _port + "), dang khoi dong lai adb daemon...");
                KillStaleAdbDaemons();
                Thread.Sleep(450);
            }

            TryBindListener();
        }

        public void StartBlocking()
        {
            TryStopPreviousInstance();
            StartListenerWithRecovery();
            ToolPaths tp = LocateTools();
            Dictionary<string, object> drvs = DetectDrivers();
            bool hasSamDrv = drvs.ContainsKey("samsungUsb") && (bool)drvs["samsungUsb"];
            LogLine("[OK] Bridge PC v1.5.1 dang lang nghe tai: http://127.0.0.1:" + _port);
            LogLine("     Thu muc Firmware : " + _fwDir);
            LogLine("     Thu muc Downloads: " + _downloadsDir);
            LogLine("     Driver Samsung   : " + (hasSamDrv ? "Da cai (" + Convert.ToString(drvs["samsungDetail"]) + ")" : "Chua cai (bam Tai Driver tren Web)"));
            LogLine("     Cong cu ADB      : " + (string.IsNullOrEmpty(tp.adbPath) ? "Chua co (bam 'Cai tu dong ADB' tren Web)" : tp.adbPath));
            LogLine("     Cong cu Odin4    : " + (string.IsNullOrEmpty(tp.odin4Path) ? "Chua co (chep odin4.exe vao thu muc tools\\)" : tp.odin4Path));

            while (!_stopping)
            {
                try
                {
                    TcpClient client = _listener.AcceptTcpClient();
                    Task.Run(delegate { HandleClient(client); });
                }
                catch (SocketException)
                {
                    if (_stopping) break;
                }
                catch (Exception ex)
                {
                    LogLine("[WARN] Accept error: " + ex.Message);
                }
            }
        }

        private Icon CreateTrayIcon()
        {
            using (Bitmap bmp = new Bitmap(32, 32))
            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.Clear(Color.Transparent);
                using (SolidBrush bg = new SolidBrush(Color.FromArgb(14, 21, 37)))
                {
                    g.FillEllipse(bg, 1, 1, 30, 30);
                }
                using (Pen ring = new Pen(Color.FromArgb(56, 189, 248), 2.2f))
                {
                    g.DrawEllipse(ring, 2, 2, 27, 27);
                }
                using (Font f = new Font("Segoe UI", 11.5f, FontStyle.Bold, GraphicsUnit.Pixel))
                using (SolidBrush fg = new SolidBrush(Color.FromArgb(240, 249, 255)))
                {
                    StringFormat sf = new StringFormat();
                    sf.Alignment = StringAlignment.Center;
                    sf.LineAlignment = StringAlignment.Center;
                    g.DrawString("TT", f, fg, new RectangleF(1, 2, 30, 29), sf);
                }
                return Icon.FromHandle(bmp.GetHicon());
            }
        }

        public void RunWithTray()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            NotifyIcon tray = new NotifyIcon();
            Icon ic = null;
            try { ic = CreateTrayIcon(); } catch { }
            tray.Icon = ic != null ? ic : SystemIcons.Application;
            tray.Text = "T&T Mobile Bridge PC v1.5.1 (127.0.0.1:" + _port + ")";

            ContextMenu menu = new ContextMenu();
            MenuItem hdr = new MenuItem("T&T Mobile Bridge PC v1.5.1 (\u0110ang ch\u1ea1y ng\u1ea7m)");
            hdr.Enabled = false;
            menu.MenuItems.Add(hdr);
            menu.MenuItems.Add("M\u1edf Web T&T Mobile", delegate {
                try { Process.Start("https://dangquoctai92-cloud.github.io/tt-mobile/"); } catch { }
            });
            menu.MenuItems.Add("M\u1edf th\u01b0 m\u1ee5c tools\\ (Odin4 / ADB)", delegate {
                try { Process.Start("explorer.exe", "\"" + _toolsDir + "\""); } catch { }
            });
            menu.MenuItems.Add("Xem nh\u1eadt k\u00fd (bridge.log)", delegate {
                try
                {
                    if (!File.Exists(_logPath)) LogLine("Khoi tao bridge.log");
                    Process.Start("notepad.exe", "\"" + _logPath + "\"");
                }
                catch { }
            });
            menu.MenuItems.Add("-");
            menu.MenuItems.Add("T\u1eaft Bridge PC", delegate {
                Stop();
                tray.Visible = false;
                tray.Dispose();
                Application.Exit();
            });

            tray.ContextMenu = menu;
            tray.DoubleClick += delegate {
                try { Process.Start("https://dangquoctai92-cloud.github.io/tt-mobile/"); } catch { }
            };
            Application.ApplicationExit += delegate {
                try { tray.Visible = false; tray.Dispose(); } catch { }
            };
            tray.Visible = true;
            try
            {
                tray.ShowBalloonTip(2500, "T&T Mobile Bridge PC", "\u0110ang ch\u1ea1y ng\u1ea7m — s\u1eb5n s\u00e0ng k\u1ebft n\u1ed1i Web & c\u00e1p USB!", ToolTipIcon.Info);
            }
            catch { }

            Task.Run(delegate {
                try
                {
                    StartBlocking();
                }
                catch (Exception ex)
                {
                    LogLine("[ERR] Khong the mo cong " + _port + ": " + ex.Message);
                    try
                    {
                        tray.Text = "T&T Bridge LOI CONG " + _port;
                        tray.ShowBalloonTip(5000, "T&T Mobile Bridge PC - L\u1ed7i c\u1ed5ng", "Kh\u00f4ng m\u1edf \u0111\u01b0\u1ee3c c\u1ed5ng 127.0.0.1:" + _port + ". Xem bridge.log!", ToolTipIcon.Error);
                    }
                    catch { }
                }
            });
            Application.Run();
        }

        public void Stop()
        {
            _stopping = true;
            try { if (_listener != null) _listener.Stop(); } catch { }
        }

        private string FindBinary(string fileName)
        {
            List<string> candidates = new List<string>();
            candidates.Add(Path.Combine(_toolsDir, fileName));
            candidates.Add(Path.Combine(Path.Combine(_toolsDir, "platform-tools"), fileName));
            candidates.Add(Path.Combine(_baseDir, fileName));
            candidates.Add(Path.Combine(@"C:\platform-tools", fileName));
            candidates.Add(Path.Combine(@"C:\adb", fileName));

            string envPath = Environment.GetEnvironmentVariable("PATH") ?? "";
            string[] pathParts = envPath.Split(';');
            for (int i = 0; i < pathParts.Length; i++)
            {
                string dir = (pathParts[i] ?? "").Trim();
                if (!string.IsNullOrEmpty(dir))
                {
                    try { candidates.Add(Path.Combine(dir, fileName)); } catch { }
                }
            }

            for (int i = 0; i < candidates.Count; i++)
            {
                try
                {
                    if (File.Exists(candidates[i])) return candidates[i];
                }
                catch { }
            }
            return "";
        }

        private ToolPaths LocateTools()
        {
            ToolPaths tp = new ToolPaths();
            tp.adbPath = FindBinary("adb.exe");
            tp.fastbootPath = FindBinary("fastboot.exe");
            tp.odin4Path = FindBinary("odin4.exe");
            if (string.IsNullOrEmpty(tp.odin4Path))
            {
                tp.odin4Path = FindBinary("odin4_cli.exe");
            }
            try
            {
                string[] odins = Directory.GetFiles(_toolsDir, "Odin3*.exe");
                if (odins.Length > 0) tp.odin3Path = odins[0];
            }
            catch { }
            return tp;
        }

        private void HandleClient(TcpClient client)
        {
            using (client)
            {
                try
                {
                    DisableHandleInheritance(client.Client);
                    client.ReceiveTimeout = 10000;
                    client.SendTimeout = 15000;
                    NetworkStream ns = client.GetStream();
                    byte[] buf = new byte[65536];
                    int read = ns.Read(buf, 0, buf.Length);
                    if (read <= 0) return;

                    string rawHead = Encoding.UTF8.GetString(buf, 0, read);
                    int headerEnd = rawHead.IndexOf("\r\n\r\n", StringComparison.Ordinal);
                    if (headerEnd < 0) headerEnd = read;

                    string headText = Encoding.UTF8.GetString(buf, 0, Math.Min(read, headerEnd));
                    string[] lines = headText.Split(new[] { "\r\n" }, StringSplitOptions.None);
                    if (lines.Length == 0) return;

                    string[] reqParts = lines[0].Split(' ');
                    if (reqParts.Length < 2) return;
                    string method = reqParts[0].ToUpperInvariant();
                    string rawTarget = reqParts[1];

                    int contentLength = 0;
                    for (int i = 1; i < lines.Length; i++)
                    {
                        int colon = lines[i].IndexOf(':');
                        if (colon > 0)
                        {
                            string hn = lines[i].Substring(0, colon).Trim();
                            if (hn.Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
                            {
                                int.TryParse(lines[i].Substring(colon + 1).Trim(), out contentLength);
                            }
                        }
                    }

                    string bodyText = "";
                    if (contentLength > 0 && headerEnd + 4 <= read)
                    {
                        int headerByteLen = Encoding.UTF8.GetByteCount(rawHead.Substring(0, headerEnd)) + 4;
                        MemoryStream msBody = new MemoryStream();
                        if (read > headerByteLen)
                        {
                            msBody.Write(buf, headerByteLen, read - headerByteLen);
                        }
                        while (msBody.Length < contentLength)
                        {
                            int n = ns.Read(buf, 0, buf.Length);
                            if (n <= 0) break;
                            msBody.Write(buf, 0, n);
                        }
                        bodyText = Encoding.UTF8.GetString(msBody.ToArray(), 0, (int)Math.Min(msBody.Length, contentLength));
                    }

                    if (method == "OPTIONS")
                    {
                        WriteHttpResponse(ns, 204, "No Content", "");
                        return;
                    }

                    string path = rawTarget;
                    string queryStr = "";
                    int qIdx = rawTarget.IndexOf('?');
                    if (qIdx >= 0)
                    {
                        path = rawTarget.Substring(0, qIdx);
                        queryStr = rawTarget.Substring(qIdx + 1);
                    }
                    Dictionary<string, string> query = ParseQuery(queryStr);
                    Dictionary<string, object> postBody = new Dictionary<string, object>();
                    if (!string.IsNullOrWhiteSpace(bodyText))
                    {
                        try
                        {
                            object parsed = _json.DeserializeObject(bodyText);
                            Dictionary<string, object> dict = parsed as Dictionary<string, object>;
                            if (dict != null) postBody = dict;
                        }
                        catch { }
                    }

                    object payload = RouteRequest(method, path, query, postBody);
                    string jsonOut = _json.Serialize(payload);
                    WriteHttpResponse(ns, 200, "OK", jsonOut);
                }
                catch (Exception ex)
                {
                    try
                    {
                        NetworkStream ns = client.GetStream();
                        Dictionary<string, object> errObj = new Dictionary<string, object>();
                        errObj["ok"] = false;
                        errObj["error"] = ex.Message;
                        WriteHttpResponse(ns, 500, "Internal Server Error", _json.Serialize(errObj));
                    }
                    catch { }
                }
            }
        }

        private void WriteHttpResponse(NetworkStream ns, int code, string reason, string body)
        {
            byte[] bodyBytes = string.IsNullOrEmpty(body) ? new byte[0] : Encoding.UTF8.GetBytes(body);
            StringBuilder sb = new StringBuilder();
            sb.AppendFormat("HTTP/1.1 {0} {1}\r\n", code, reason);
            sb.Append("Access-Control-Allow-Origin: *\r\n");
            sb.Append("Access-Control-Allow-Private-Network: true\r\n");
            sb.Append("Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n");
            sb.Append("Access-Control-Allow-Headers: Content-Type, Authorization, X-Requested-With, Access-Control-Request-Private-Network\r\n");
            sb.Append("Cache-Control: no-store\r\n");
            sb.Append("Content-Type: application/json; charset=utf-8\r\n");
            sb.AppendFormat("Content-Length: {0}\r\n", bodyBytes.Length);
            sb.Append("Connection: close\r\n\r\n");
            byte[] headBytes = Encoding.ASCII.GetBytes(sb.ToString());
            ns.Write(headBytes, 0, headBytes.Length);
            if (bodyBytes.Length > 0) ns.Write(bodyBytes, 0, bodyBytes.Length);
            ns.Flush();
        }

        private Dictionary<string, string> ParseQuery(string qs)
        {
            Dictionary<string, string> d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(qs)) return d;
            string[] pairs = qs.Split('&');
            for (int i = 0; i < pairs.Length; i++)
            {
                if (string.IsNullOrEmpty(pairs[i])) continue;
                int eq = pairs[i].IndexOf('=');
                if (eq >= 0)
                {
                    string k = Uri.UnescapeDataString(pairs[i].Substring(0, eq).Replace('+', ' '));
                    string v = Uri.UnescapeDataString(pairs[i].Substring(eq + 1).Replace('+', ' '));
                    d[k] = v;
                }
                else
                {
                    d[Uri.UnescapeDataString(pairs[i].Replace('+', ' '))] = "";
                }
            }
            return d;
        }

        private string GetStr(Dictionary<string, object> d, string key)
        {
            object v;
            if (d != null && d.TryGetValue(key, out v) && v != null) return Convert.ToString(v);
            return "";
        }

        private object RouteRequest(string method, string path, Dictionary<string, string> query, Dictionary<string, object> body)
        {
            if (path == "/health")
            {
                return BuildHealth();
            }
            if (path == "/api/samsung/detect")
            {
                return DetectSamsung();
            }
            if (path == "/api/samsung/fw-check")
            {
                string model = query.ContainsKey("model") ? query["model"] : "";
                string csc = query.ContainsKey("csc") ? query["csc"] : "XXV";
                return CheckSamsungFw(model, csc);
            }
            if (path == "/api/samsung/local-fw")
            {
                string model = query.ContainsKey("model") ? query["model"] : "";
                string build = query.ContainsKey("build") ? query["build"] : "";
                string saveDir = query.ContainsKey("saveDir") ? query["saveDir"] : "";
                return FindLocalFirmware(model, build, saveDir);
            }
            if (path == "/api/samsung/pick-file" && method == "POST")
            {
                return PickFirmwareFile();
            }
            if (path == "/api/samsung/pick-save-path" && method == "POST")
            {
                return PickSaveLocation(GetStr(body, "suggestedName"));
            }
            if (path == "/api/samsung/download" && method == "POST")
            {
                string model = GetStr(body, "model");
                string csc = GetStr(body, "csc");
                string build = GetStr(body, "build");
                string saveDir = GetStr(body, "saveDir");
                if (string.IsNullOrEmpty(csc)) csc = "XXV";
                Dictionary<string, object> local = FindLocalFirmware(model, build, saveDir);
                Dictionary<string, object> res = new Dictionary<string, object>();
                res["ok"] = true;
                res["mode"] = "browser_watch";
                res["samfwUrl"] = string.Format("https://samfw.com/firmware/{0}/{1}", NormalizeModel(model), csc.ToUpperInvariant());
                res["firmwareDir"] = _fwDir;
                res["downloadsDir"] = _downloadsDir;
                object lf;
                if (local.TryGetValue("localFile", out lf) && lf != null)
                {
                    res["alreadyExists"] = true;
                    res["localFile"] = lf;
                }
                return res;
            }
            if (path == "/api/samsung/flash" && method == "POST")
            {
                return StartSamsungFlash(body);
            }
            if (path == "/api/samsung/flash-status")
            {
                return GetFlashStatus();
            }
            if (path == "/api/samsung/abort" && method == "POST")
            {
                return AbortFlash();
            }
            if (path == "/api/device/bootloader")
            {
                return CheckBootloader();
            }
            if (path == "/api/device/action" && method == "POST")
            {
                return RunDeviceAction(GetStr(body, "action"));
            }
            if (path == "/api/tools/setup-adb" && method == "POST")
            {
                return StartSetupAdb();
            }
            if (path == "/api/tools/open-folder" && method == "POST")
            {
                try { Process.Start("explorer.exe", "\"" + _toolsDir + "\""); } catch { }
                Dictionary<string, object> of = new Dictionary<string, object>();
                of["ok"] = true;
                of["path"] = _toolsDir;
                return of;
            }
            if (path == "/api/shutdown" && method == "POST")
            {
                Task.Run(delegate {
                    Thread.Sleep(180);
                    Stop();
                    try { Application.Exit(); } catch { }
                });
                Dictionary<string, object> sd = new Dictionary<string, object>();
                sd["ok"] = true;
                sd["stopping"] = true;
                return sd;
            }
            Dictionary<string, object> nf = new Dictionary<string, object>();
            nf["ok"] = false;
            nf["error"] = "Endpoint not found: " + path;
            return nf;
        }

        private bool HasDriverStoreMatch(string[] prefixes)
        {
            try
            {
                string repoDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), @"System32\DriverStore\FileRepository");
                if (!Directory.Exists(repoDir)) return false;
                string[] dirs = Directory.GetDirectories(repoDir);
                for (int i = 0; i < dirs.Length; i++)
                {
                    string dn = Path.GetFileName(dirs[i]).ToLowerInvariant();
                    for (int j = 0; j < prefixes.Length; j++)
                    {
                        if (dn.StartsWith(prefixes[j], StringComparison.OrdinalIgnoreCase)) return true;
                    }
                }
            }
            catch { }
            return false;
        }

        private Dictionary<string, object> DetectDrivers()
        {
            bool samsungUsb = false;
            string samsungDetail = "";

            try
            {
                string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
                string pf86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
                string[] samDirs = new[] {
                    string.IsNullOrEmpty(pf) ? "" : Path.Combine(pf, @"SAMSUNG\USB Drivers"),
                    string.IsNullOrEmpty(pf86) ? "" : Path.Combine(pf86, @"SAMSUNG\USB Drivers")
                };
                for (int i = 0; i < samDirs.Length; i++)
                {
                    if (!string.IsNullOrEmpty(samDirs[i]) && Directory.Exists(samDirs[i]))
                    {
                        samsungUsb = true;
                        samsungDetail = "Program Files";
                        break;
                    }
                }
            }
            catch { }

            if (!samsungUsb)
            {
                string[] regPaths = new[] {
                    @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
                    @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
                };
                for (int rp = 0; rp < regPaths.Length && !samsungUsb; rp++)
                {
                    try
                    {
                        using (RegistryKey baseKey = Registry.LocalMachine.OpenSubKey(regPaths[rp]))
                        {
                            if (baseKey == null) continue;
                            string[] subs = baseKey.GetSubKeyNames();
                            for (int i = 0; i < subs.Length; i++)
                            {
                                try
                                {
                                    using (RegistryKey sk = baseKey.OpenSubKey(subs[i]))
                                    {
                                        if (sk == null) continue;
                                        string dn = Convert.ToString(sk.GetValue("DisplayName") ?? "");
                                        if (dn.IndexOf("samsung", StringComparison.OrdinalIgnoreCase) >= 0 &&
                                            dn.IndexOf("usb", StringComparison.OrdinalIgnoreCase) >= 0)
                                        {
                                            string ver = Convert.ToString(sk.GetValue("DisplayVersion") ?? "").Trim();
                                            samsungUsb = true;
                                            samsungDetail = string.IsNullOrEmpty(ver) ? dn : ("v" + ver);
                                            break;
                                        }
                                    }
                                }
                                catch { }
                            }
                        }
                    }
                    catch { }
                }
            }

            if (!samsungUsb && HasDriverStoreMatch(new[] { "ssudmdm", "ssudbus" }))
            {
                samsungUsb = true;
                samsungDetail = "Windows DriverStore (ssud)";
            }

            Dictionary<string, object> d = new Dictionary<string, object>();
            d["samsungUsb"] = samsungUsb;
            d["samsungDetail"] = samsungDetail;
            d["qualcomm9008"] = HasDriverStoreMatch(new[] { "qcusbser", "qcdiag" });
            d["mtk"] = HasDriverStoreMatch(new[] { "mtk", "mediatek", "usb2ser" });
            return d;
        }

        private Dictionary<string, object> BuildHealth()
        {
            ToolPaths tp = LocateTools();
            Dictionary<string, object> tools = new Dictionary<string, object>();
            tools["adb"] = !string.IsNullOrEmpty(tp.adbPath);
            tools["fastboot"] = !string.IsNullOrEmpty(tp.fastbootPath);
            tools["odin"] = !string.IsNullOrEmpty(tp.odin4Path) || !string.IsNullOrEmpty(tp.odin3Path);
            tools["adbPath"] = tp.adbPath;
            tools["odinPath"] = !string.IsNullOrEmpty(tp.odin4Path) ? tp.odin4Path : tp.odin3Path;
            tools["setupStatus"] = _setupStatus;

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["name"] = "T&T Mobile Bridge PC";
            res["version"] = "1.5.1";
            res["port"] = _port;
            res["platform"] = "windows";
            res["firmwareDir"] = _fwDir;
            res["downloadsDir"] = _downloadsDir;
            res["tools"] = tools;
            res["drivers"] = DetectDrivers();
            return res;
        }

        private string NormalizeModel(string raw)
        {
            string s = (raw ?? "").Trim().ToUpperInvariant().Replace(" ", "");
            if (string.IsNullOrEmpty(s)) return "";
            return s.StartsWith("SM-") ? s : ("SM-" + s);
        }

        private string ExtractBitFromAp(string ap)
        {
            if (string.IsNullOrEmpty(ap)) return "";
            string clean = ap.Trim();
            if (clean.Length >= 5)
            {
                char ch = clean[clean.Length - 5];
                if (char.IsLetterOrDigit(ch))
                {
                    return "Bit " + char.ToUpperInvariant(ch);
                }
            }
            return "";
        }

        private string RunCmd(string exePath, string args, int timeoutMs)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = exePath;
                psi.Arguments = args;
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                using (Process p = Process.Start(psi))
                {
                    string outTxt = p.StandardOutput.ReadToEnd();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                    }
                    return outTxt ?? "";
                }
            }
            catch
            {
                return "";
            }
        }

        private string RunCmdCombined(string exePath, string args, int timeoutMs)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = exePath;
                psi.Arguments = args;
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                psi.StandardErrorEncoding = Encoding.UTF8;
                using (Process p = Process.Start(psi))
                {
                    Task<string> errTask = p.StandardError.ReadToEndAsync();
                    string outTxt = p.StandardOutput.ReadToEnd();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                    }
                    string errTxt = "";
                    try { if (errTask.Wait(400)) errTxt = errTask.Result; } catch { }
                    return ((outTxt ?? "") + "\n" + (errTxt ?? "")).Trim();
                }
            }
            catch
            {
                return "";
            }
        }

        private Dictionary<string, object> CheckBootloader()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["connected"] = false;
            res["channel"] = "none";
            res["status"] = "none";
            res["label"] = "Ch\u01b0a k\u1ebft n\u1ed1i thi\u1ebft b\u1ecb";
            res["hint"] = "C\u1eafm c\u00e1p USB (b\u1eadt G\u1ee1 l\u1ed7i USB ADB ho\u1eb7c \u0111\u01b0a v\u00e0o Fastboot) r\u1ed3i b\u1ea5m Ki\u1ec3m tra l\u1ea1i.";

            ToolPaths tp = LocateTools();

            // 1. Check via ADB
            if (!string.IsNullOrEmpty(tp.adbPath))
            {
                string devList = RunCmd(tp.adbPath, "devices", 2500);
                string adbSerial = "";
                string[] dlLines = devList.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b");
                    if (mDev.Success) { adbSerial = mDev.Groups[1].Value; break; }
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    string propsRaw = RunCmd(tp.adbPath, "-s " + adbSerial + " shell \"getprop ro.boot.flash.locked; echo '@@'; getprop ro.boot.verifiedbootstate; echo '@@'; getprop sys.oem_unlock_allowed; echo '@@'; getprop ro.oem_unlock_supported; echo '@@'; getprop ro.boot.warranty_bit; echo '@@'; getprop ro.boot.kg.status; echo '@@'; getprop ro.product.model; echo '@@'; getprop ro.product.manufacturer\"", 3500);
                    string[] segs = propsRaw.Split(new[] { "@@" }, StringSplitOptions.None);
                    string flashLocked = segs.Length > 0 ? segs[0].Trim() : "";
                    string verified = segs.Length > 1 ? segs[1].Trim().ToLowerInvariant() : "";
                    string oemAllowedStr = segs.Length > 2 ? segs[2].Trim() : "";
                    string oemSuppStr = segs.Length > 3 ? segs[3].Trim() : "";
                    string warrantyBit = segs.Length > 4 ? segs[4].Trim() : "";
                    string kgStatus = segs.Length > 5 ? segs[5].Trim() : "";
                    string model = segs.Length > 6 ? segs[6].Trim() : "";
                    string mfg = segs.Length > 7 ? segs[7].Trim() : "";

                    string st = "unknown";
                    if (flashLocked == "0" || verified == "orange") st = "unlocked";
                    else if (flashLocked == "1" || verified == "green") st = "locked";

                    res["connected"] = true;
                    res["channel"] = "adb";
                    res["serial"] = adbSerial;
                    res["status"] = st;
                    res["verifiedBoot"] = string.IsNullOrEmpty(verified) ? "unknown" : verified;
                    if (oemAllowedStr == "1") res["oemUnlockAllowed"] = true;
                    else if (oemAllowedStr == "0") res["oemUnlockAllowed"] = false;
                    else res["oemUnlockAllowed"] = null;
                    res["oemSupported"] = (oemSuppStr == "1");
                    if (!string.IsNullOrEmpty(warrantyBit))
                        res["knoxBit"] = (warrantyBit == "0" || warrantyBit == "1") ? ("0x" + warrantyBit) : warrantyBit;
                    if (!string.IsNullOrEmpty(kgStatus)) res["kgState"] = kgStatus;
                    if (!string.IsNullOrEmpty(model)) res["model"] = model;
                    if (!string.IsNullOrEmpty(mfg)) res["manufacturer"] = mfg;

                    if (st == "unlocked")
                    {
                        res["label"] = "\u0110\u00e3 Unlock Bootloader";
                        res["hint"] = "Thi\u1ebft b\u1ecb \u0111\u00e3 m\u1edf kh\u00f3a Bootloader (c\u00f3 th\u1ec3 n\u1ea1p ROM cook, TWRP, root ho\u1eb7c ROM Stock).";
                    }
                    else if (st == "locked")
                    {
                        res["label"] = "\u0110ang Kh\u00f3a (Locked)";
                        res["hint"] = (res["oemUnlockAllowed"] is bool && (bool)res["oemUnlockAllowed"])
                            ? "Bootloader \u0111ang kh\u00f3a nh\u01b0ng \u0111\u00e3 b\u1eadt OEM Unlock \u2014 n\u1ea1p ROM Stock an to\u00e0n, ho\u1eb7c c\u00f3 th\u1ec3 Unlock trong Download/Fastboot."
                            : "Bootloader \u0111ang kh\u00f3a & ch\u01b0a b\u1eadt OEM Unlock \u2014 ch\u1ec9 n\u00ean n\u1ea1p ROM Stock ch\u00ednh h\u00e3ng (\u0111\u00fang v\u00f9ng & Binary Bit).";
                    }
                    else
                    {
                        res["label"] = "Kh\u00f4ng r\u00f5 tr\u1ea1ng th\u00e1i";
                        res["hint"] = "M\u00e1y \u0111ang k\u1ebft n\u1ed1i ADB nh\u01b0ng ROM kh\u00f4ng tr\u1ea3 thu\u1ed9c t\u00ednh ro.boot.flash.locked. Th\u1eed ki\u1ec3m tra \u1edf Fastboot/Download Mode.";
                    }
                    return res;
                }
            }

            // 2. Check via Fastboot (Xiaomi, OnePlus, Vivo, Nokia...)
            if (!string.IsNullOrEmpty(tp.fastbootPath))
            {
                string fbDev = RunCmdCombined(tp.fastbootPath, "devices", 2500);
                if (!string.IsNullOrWhiteSpace(fbDev) && Regex.IsMatch(fbDev, @"\S+\s+fastboot\b", RegexOptions.IgnoreCase))
                {
                    string fbInfo = RunCmdCombined(tp.fastbootPath, "getvar unlocked", 3000) + "\n" +
                                    RunCmdCombined(tp.fastbootPath, "oem device-info", 3000) + "\n" +
                                    RunCmdCombined(tp.fastbootPath, "getvar product", 2500);
                    Match mUnl = Regex.Match(fbInfo, @"(?:unlocked|Device unlocked)\s*:\s*(yes|true|no|false)", RegexOptions.IgnoreCase);
                    Match mProd = Regex.Match(fbInfo, @"product\s*:\s*(\S+)", RegexOptions.IgnoreCase);

                    res["connected"] = true;
                    res["channel"] = "fastboot";
                    if (mProd.Success) res["model"] = mProd.Groups[1].Value.Trim();

                    if (mUnl.Success)
                    {
                        string v = mUnl.Groups[1].Value.ToLowerInvariant();
                        bool isUnl = (v == "yes" || v == "true");
                        res["status"] = isUnl ? "unlocked" : "locked";
                        res["label"] = isUnl ? "\u0110\u00e3 Unlock Bootloader" : "\u0110ang Kh\u00f3a (Locked)";
                        res["hint"] = isUnl
                            ? "Fastboot x\u00e1c nh\u1eadn \u0111\u00e3 Unlock \u2014 n\u1ea1p \u0111\u01b0\u1ee3c m\u1ecdi ROM Fastboot (.tgz / Quốc tế / Nội địa)."
                            : "Fastboot \u0111ang kh\u00f3a \u2014 c\u1ea7n m\u1edf kh\u00f3a Bootloader tr\u01b0\u1edbc khi n\u1ea1p ROM kh\u00e1c khu v\u1ef1c ho\u1eb7c c\u00e0i TWRP.";
                    }
                    else
                    {
                        res["status"] = "unknown";
                        res["label"] = "Fastboot \u0111\u00e3 k\u1ebft n\u1ed1i";
                        res["hint"] = "M\u00e1y \u0111ang \u1edf Fastboot nh\u01b0ng h\u00e3ng kh\u00f4ng tr\u1ea3 getvar unlocked (ki\u1ec3m tra tr\u1ef1c ti\u1ebfp tr\u00ean m\u00e0n h\u00ecnh Fastboot).";
                    }
                    return res;
                }
            }

            // 3. Check Samsung Download Mode / Modem via WMI
            try
            {
                ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                    "SELECT Name, DeviceID, PNPClass FROM Win32_PnPEntity WHERE DeviceID LIKE '%VID_04E8%' AND Status='OK'"
                );
                bool hasSamUsb = false;
                bool hasDlMode = false;
                string modemCom = "";
                foreach (ManagementObject obj in searcher.Get())
                {
                    hasSamUsb = true;
                    string name = Convert.ToString(obj["Name"] ?? "");
                    string devId = Convert.ToString(obj["DeviceID"] ?? "").ToUpperInvariant();
                    string pnpClass = Convert.ToString(obj["PNPClass"] ?? "");
                    if (devId.Contains("PID_685D") || devId.Contains("PID_68C3") ||
                        name.IndexOf("Download Mode", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        hasDlMode = true;
                    }
                    else if (string.IsNullOrEmpty(modemCom))
                    {
                        Match mCom = Regex.Match(name, @"\((COM\d+)\)", RegexOptions.IgnoreCase);
                        if (mCom.Success && (pnpClass.Equals("Modem", StringComparison.OrdinalIgnoreCase) ||
                                             name.IndexOf("Modem", StringComparison.OrdinalIgnoreCase) >= 0))
                        {
                            modemCom = mCom.Groups[1].Value.ToUpperInvariant();
                        }
                    }
                }
                if (hasDlMode)
                {
                    string dlCom = "";
                    string mdCom = "";
                    FindSamsungComPorts(out dlCom, out mdCom);
                    Dictionary<string, string> dvif = !string.IsNullOrEmpty(dlCom) ? ReadDownloadModeDvif(dlCom) : new Dictionary<string, string>();
                    string dvModel;
                    if (dvif.TryGetValue("MODEL", out dvModel) && !string.IsNullOrEmpty(dvModel)) res["model"] = NormalizeModel(dvModel);
                    if (!string.IsNullOrEmpty(dlCom)) res["port"] = dlCom;
                    res["connected"] = true;
                    res["channel"] = "download_mode";
                    res["status"] = "check_screen";
                    res["label"] = "Xem tr\u00ean m\u00e0n h\u00ecnh Download Mode";
                    res["hint"] = "\u0110\u1ecdc d\u00f2ng OEM LOCK (OFF (U) = m\u1edf kh\u00f3a, ON (L) = \u0111ang kh\u00f3a) v\u00e0 KG STATUS tr\u00ean m\u00e0n h\u00ecnh xanh c\u1ee7a m\u00e1y.";
                    return res;
                }
                if (hasSamUsb)
                {
                    if (!string.IsNullOrEmpty(modemCom))
                    {
                        string atOut = ReadAtDevConInfo(modemCom);
                        Match mLk = Regex.Match(atOut ?? "", @"LOCK\(([^)]+)\)");
                        if (mLk.Success) res["lockTag"] = mLk.Groups[1].Value.Trim();
                    }
                    res["connected"] = true;
                    res["channel"] = "usb";
                    res["status"] = "unknown";
                    res["label"] = "C\u1ea7n b\u1eadt G\u1ee1 l\u1ed7i USB (ADB)";
                    res["hint"] = "\u0110\u00e3 th\u1ea5y c\u00e1p Samsung MTP/Modem nh\u01b0ng ch\u01b0a b\u1eadt ADB. B\u1eadt G\u1ee1 l\u1ed7i USB \u0111\u1ec3 \u0111\u1ecdc ch\u00ednh x\u00e1c Unlock Bootloader, OEM Unlock v\u00e0 Knox.";
                    return res;
                }
            }
            catch { }

            return res;
        }

        private void FindSamsungComPorts(out string downloadCom, out string modemCom)
        {
            downloadCom = "";
            modemCom = "";
            try
            {
                ManagementObjectSearcher s1 = new ManagementObjectSearcher("SELECT AttachedTo, PNPDeviceID, Name FROM Win32_POTSModem WHERE Status='OK'");
                foreach (ManagementObject o in s1.Get())
                {
                    string com = Convert.ToString(o["AttachedTo"] ?? "").Trim().ToUpperInvariant();
                    string pid = Convert.ToString(o["PNPDeviceID"] ?? "").ToUpperInvariant();
                    string nm = Convert.ToString(o["Name"] ?? "");
                    if (string.IsNullOrEmpty(com)) continue;
                    if (!pid.Contains("VID_04E8") && nm.IndexOf("SAMSUNG", StringComparison.OrdinalIgnoreCase) < 0) continue;
                    if (pid.Contains("PID_685D") || pid.Contains("PID_68C3"))
                    {
                        if (string.IsNullOrEmpty(downloadCom)) downloadCom = com;
                    }
                    else if (string.IsNullOrEmpty(modemCom)) modemCom = com;
                }
            }
            catch { }

            if (!string.IsNullOrEmpty(downloadCom)) return;
            try
            {
                ManagementObjectSearcher s2 = new ManagementObjectSearcher("SELECT DeviceID, PNPDeviceID, Name FROM Win32_SerialPort WHERE Status='OK'");
                foreach (ManagementObject o in s2.Get())
                {
                    string com = Convert.ToString(o["DeviceID"] ?? "").Trim().ToUpperInvariant();
                    string pid = Convert.ToString(o["PNPDeviceID"] ?? "").ToUpperInvariant();
                    string nm = Convert.ToString(o["Name"] ?? "");
                    if (string.IsNullOrEmpty(com)) continue;
                    if (!pid.Contains("VID_04E8") && nm.IndexOf("SAMSUNG", StringComparison.OrdinalIgnoreCase) < 0) continue;
                    if (pid.Contains("PID_685D") || pid.Contains("PID_68C3"))
                    {
                        if (string.IsNullOrEmpty(downloadCom)) downloadCom = com;
                    }
                    else if (string.IsNullOrEmpty(modemCom)) modemCom = com;
                }
            }
            catch { }
        }

        private Dictionary<string, string> ReadDownloadModeDvif(string comPort)
        {
            Dictionary<string, string> empty = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(comPort)) return empty;

            lock (_comLock)
            {
                if (_lastDvifMap != null && _lastDvifPort == comPort && (DateTime.UtcNow - _lastDvifTime).TotalSeconds < 3.0)
                {
                    return new Dictionary<string, string>(_lastDvifMap, StringComparer.OrdinalIgnoreCase);
                }

                Dictionary<string, string> map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                SerialPort sp = null;
                try
                {
                    sp = new SerialPort(comPort, 115200, Parity.None, 8, StopBits.One);
                    sp.ReadTimeout = 900;
                    sp.WriteTimeout = 900;
                    sp.DtrEnable = true;
                    sp.RtsEnable = true;
                    sp.Open();
                    Thread.Sleep(50);
                    try { sp.DiscardInBuffer(); } catch { }
                    byte[] cmd = Encoding.ASCII.GetBytes("DVIF");
                    sp.Write(cmd, 0, cmd.Length);

                    byte[] buf = new byte[4096];
                    int total = 0;
                    DateTime deadline = DateTime.UtcNow.AddMilliseconds(900);
                    while (DateTime.UtcNow < deadline && total < buf.Length)
                    {
                        int avail = sp.BytesToRead;
                        if (avail > 0)
                        {
                            int n = sp.Read(buf, total, Math.Min(avail, buf.Length - total));
                            total += n;
                            if (total > 10 && buf[total - 1] == 0x23) break;
                        }
                        else
                        {
                            Thread.Sleep(35);
                        }
                    }
                    if (total > 0)
                    {
                        string raw = Encoding.ASCII.GetString(buf, 0, total).Trim();
                        raw = raw.Replace("@#", "");
                        string[] parts = raw.Split(';');
                        for (int i = 0; i < parts.Length; i++)
                        {
                            int eq = parts[i].IndexOf('=');
                            if (eq > 0)
                            {
                                string k = parts[i].Substring(0, eq).Trim().ToUpperInvariant();
                                string v = parts[i].Substring(eq + 1).Trim();
                                if (!string.IsNullOrEmpty(k)) map[k] = v;
                            }
                        }
                    }
                }
                catch (Exception ex)
                {
                    LogLine("[WARN] DVIF read failed on " + comPort + ": " + ex.Message);
                }
                finally
                {
                    if (sp != null)
                    {
                        try { if (sp.IsOpen) sp.Close(); } catch { }
                        try { sp.Dispose(); } catch { }
                    }
                }

                if (map.Count > 0)
                {
                    _lastDvifPort = comPort;
                    _lastDvifTime = DateTime.UtcNow;
                    _lastDvifMap = new Dictionary<string, string>(map, StringComparer.OrdinalIgnoreCase);
                }
                return map;
            }
        }

        private Dictionary<string, object> DetectSamsung()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["connected"] = false;
            res["brand"] = "samsung";
            res["inDownloadMode"] = false;
            res["adbReady"] = false;
            res["needsDriverOrAdb"] = false;

            string downloadCom = "";
            string modemCom = "";
            FindSamsungComPorts(out downloadCom, out modemCom);
            string mtpName = "";
            List<string> pnpList = new List<string>();

            try
            {
                ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                    "SELECT Name, DeviceID, PNPClass FROM Win32_PnPEntity WHERE DeviceID LIKE '%VID_04E8%' AND Status='OK'"
                );
                foreach (ManagementObject obj in searcher.Get())
                {
                    string name = Convert.ToString(obj["Name"] ?? "");
                    string devId = Convert.ToString(obj["DeviceID"] ?? "").ToUpperInvariant();
                    string pnpClass = Convert.ToString(obj["PNPClass"] ?? "");
                    if (string.IsNullOrEmpty(name)) continue;
                    pnpList.Add(name + " [" + devId + "]");

                    Match mCom = Regex.Match(name, @"\((COM\d+)\)", RegexOptions.IgnoreCase);
                    string com = mCom.Success ? mCom.Groups[1].Value.ToUpperInvariant() : "";

                    if (devId.Contains("PID_685D") || devId.Contains("PID_68C3") ||
                        name.IndexOf("Download Mode", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        res["connected"] = true;
                        res["inDownloadMode"] = true;
                        if (!string.IsNullOrEmpty(com) && string.IsNullOrEmpty(downloadCom)) downloadCom = com;
                    }
                    else if (!string.IsNullOrEmpty(com) &&
                             (pnpClass.Equals("Modem", StringComparison.OrdinalIgnoreCase) ||
                              name.IndexOf("Modem", StringComparison.OrdinalIgnoreCase) >= 0))
                    {
                        res["connected"] = true;
                        if (string.IsNullOrEmpty(modemCom)) modemCom = com;
                    }
                    else
                    {
                        res["connected"] = true;
                        if (string.IsNullOrEmpty(mtpName) &&
                            name.IndexOf("Composite", StringComparison.OrdinalIgnoreCase) < 0 &&
                            name.IndexOf("USB Root", StringComparison.OrdinalIgnoreCase) < 0)
                        {
                            mtpName = name;
                        }
                        if (string.IsNullOrEmpty(mtpName)) mtpName = name;
                    }
                }
            }
            catch (Exception ex)
            {
                res["wmiError"] = ex.Message;
            }

            if (!string.IsNullOrEmpty(downloadCom))
            {
                res["connected"] = true;
                res["inDownloadMode"] = true;
                res["port"] = downloadCom;
                res["mode"] = "Download Mode (Odin)";

                Dictionary<string, string> dvif = ReadDownloadModeDvif(downloadCom);
                if (dvif.Count > 0)
                {
                    res["source"] = "download-dvif";
                    string dvModel, dvSales, dvVer, dvUn, dvDid, dvCapa, dvTemp;
                    if (dvif.TryGetValue("MODEL", out dvModel) && !string.IsNullOrEmpty(dvModel))
                        res["modelCode"] = NormalizeModel(dvModel);
                    if (dvif.TryGetValue("SALES", out dvSales) && !string.IsNullOrEmpty(dvSales))
                        res["csc"] = dvSales.Trim().ToUpperInvariant();
                    if (dvif.TryGetValue("VER", out dvVer) && !string.IsNullOrEmpty(dvVer))
                    {
                        string ap = dvVer.Split('/')[0].Trim();
                        res["currentBuild"] = ap;
                        string bit = ExtractBitFromAp(ap);
                        if (!string.IsNullOrEmpty(bit)) res["bit"] = bit;
                    }
                    if (dvif.TryGetValue("UN", out dvUn) && !string.IsNullOrEmpty(dvUn))
                        res["imei"] = dvUn.Trim();
                    else if (dvif.TryGetValue("DID", out dvDid) && !string.IsNullOrEmpty(dvDid))
                        res["imei"] = dvDid.Trim();
                    if (dvif.TryGetValue("CAPA", out dvCapa) && !string.IsNullOrEmpty(dvCapa))
                        res["storage"] = dvCapa.Trim() + " GB";
                    if (dvif.TryGetValue("TMU_TEMP", out dvTemp) && !string.IsNullOrEmpty(dvTemp))
                        res["temp"] = dvTemp.Trim() + "\u00b0C";
                }
            }
            else if ((bool)res["inDownloadMode"])
            {
                res["port"] = "USB Download";
                res["mode"] = "Download Mode (Odin)";
            }

            // Layer 2: Try Samsung Modem AT+DEVCONINFO (skip if in Download Mode)
            if (!string.IsNullOrEmpty(modemCom) && !(bool)res["inDownloadMode"])
            {
                res["port"] = modemCom;
                if (!res.ContainsKey("mode")) res["mode"] = "MTP + Modem COM";
                string atOut = ReadAtDevConInfo(modemCom);
                if (!string.IsNullOrEmpty(atOut))
                {
                    Match mn = Regex.Match(atOut, @"MN\(([^)]+)\)");
                    Match aid = Regex.Match(atOut, @"AID\(([^)]+)\)");
                    Match ver = Regex.Match(atOut, @"VER\(([^)]+)\)");
                    Match imei = Regex.Match(atOut, @"IMEI\(([^)]+)\)");
                    Match sn = Regex.Match(atOut, @"SN\(([^)]+)\)");

                    if (mn.Success) res["modelCode"] = NormalizeModel(mn.Groups[1].Value);
                    if (aid.Success) res["csc"] = aid.Groups[1].Value.Trim().ToUpperInvariant();
                    if (imei.Success && !string.IsNullOrWhiteSpace(imei.Groups[1].Value))
                        res["imei"] = imei.Groups[1].Value.Trim();
                    else if (sn.Success && !string.IsNullOrWhiteSpace(sn.Groups[1].Value))
                        res["imei"] = sn.Groups[1].Value.Trim();

                    if (ver.Success)
                    {
                        string vStr = ver.Groups[1].Value.Trim();
                        string ap = vStr.Split('/')[0].Trim();
                        res["currentBuild"] = ap;
                        string bit = ExtractBitFromAp(ap);
                        if (!string.IsNullOrEmpty(bit)) res["bit"] = bit;
                    }
                }
            }

            // Layer 3: Try ADB if adb.exe exists
            ToolPaths tp = LocateTools();
            if (!string.IsNullOrEmpty(tp.adbPath))
            {
                string devList = RunCmd(tp.adbPath, "devices -l", 3000);
                string adbSerial = "";
                string adbModelProp = "";
                string[] dlLines = devList.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b(.*)$");
                    if (mDev.Success)
                    {
                        adbSerial = mDev.Groups[1].Value;
                        Match mMod = Regex.Match(mDev.Groups[2].Value, @"model:(\S+)");
                        if (mMod.Success) adbModelProp = mMod.Groups[1].Value;
                        break;
                    }
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    res["connected"] = true;
                    res["adbReady"] = true;
                    res["serial"] = adbSerial;
                    if (!res.ContainsKey("imei") || string.IsNullOrEmpty(Convert.ToString(res["imei"])))
                        res["imei"] = adbSerial;

                    string props = RunCmd(tp.adbPath, "-s " + adbSerial + " shell \"getprop ro.product.model; getprop ro.csc.sales_code; getprop ril.sales_code; getprop ro.bootloader; getprop ro.build.version.release; dumpsys battery\"", 3500);
                    string[] pl = props.Split(new[] { '\r', '\n' }, StringSplitOptions.None);
                    if (pl.Length >= 1 && !string.IsNullOrWhiteSpace(pl[0]))
                    {
                        string mCode = NormalizeModel(pl[0]);
                        if (!string.IsNullOrEmpty(mCode)) res["modelCode"] = mCode;
                    }
                    else if (!string.IsNullOrEmpty(adbModelProp))
                    {
                        res["modelCode"] = NormalizeModel(adbModelProp);
                    }

                    string cscVal = "";
                    if (pl.Length >= 2 && !string.IsNullOrWhiteSpace(pl[1])) cscVal = pl[1].Trim().ToUpperInvariant();
                    if (string.IsNullOrEmpty(cscVal) && pl.Length >= 3 && !string.IsNullOrWhiteSpace(pl[2])) cscVal = pl[2].Trim().ToUpperInvariant();
                    if (!string.IsNullOrEmpty(cscVal) && !res.ContainsKey("csc")) res["csc"] = cscVal;

                    if (pl.Length >= 4 && !string.IsNullOrWhiteSpace(pl[3]))
                    {
                        string bl = pl[3].Trim();
                        string bit = ExtractBitFromAp(bl);
                        if (!string.IsNullOrEmpty(bit)) res["bit"] = bit;
                    }
                    if (pl.Length >= 5 && !string.IsNullOrWhiteSpace(pl[4]))
                    {
                        res["androidVersion"] = "Android " + pl[4].Trim();
                    }
                    Match mBat = Regex.Match(props, @"level:\s*(\d+)");
                    if (mBat.Success) res["bat"] = mBat.Groups[1].Value + "%";

                    if (!res.ContainsKey("port")) res["port"] = "ADB (" + adbSerial + ")";
                    if (!(bool)res["inDownloadMode"]) res["mode"] = "ADB + MTP Ready";
                }
            }

            if ((bool)res["connected"] && !res.ContainsKey("modelCode"))
            {
                if (!res.ContainsKey("port")) res["port"] = "USB (MTP)";
                if (!res.ContainsKey("mode")) res["mode"] = "MTP (Chua bat ADB / chua doc duoc Modem COM)";
                res["friendlyName"] = mtpName;
                res["needsDriverOrAdb"] = true;
            }

            if (!res.ContainsKey("csc") && res.ContainsKey("modelCode")) res["csc"] = "XXV";
            if (!res.ContainsKey("bat")) res["bat"] = "\u2014";
            if ((bool)res["adbReady"] || (bool)res["inDownloadMode"])
            {
                try { res["bootloader"] = CheckBootloader(); } catch { }
            }
            res["pnpDevices"] = pnpList;
            return res;
        }

        private string ReadAtDevConInfo(string comPort)
        {
            SerialPort sp = null;
            try
            {
                sp = new SerialPort(comPort, 115200, Parity.None, 8, StopBits.One);
                sp.ReadTimeout = 500;
                sp.WriteTimeout = 500;
                sp.DtrEnable = true;
                sp.RtsEnable = true;
                sp.NewLine = "\r\n";
                sp.Open();
                Thread.Sleep(60);
                try { sp.DiscardInBuffer(); sp.DiscardOutBuffer(); } catch { }
                sp.Write("AT+DEVCONINFO\r\n");
                StringBuilder sb = new StringBuilder();
                DateTime deadline = DateTime.UtcNow.AddMilliseconds(900);
                while (DateTime.UtcNow < deadline)
                {
                    try
                    {
                        string chunk = sp.ReadExisting();
                        if (!string.IsNullOrEmpty(chunk))
                        {
                            sb.Append(chunk);
                            string cur = sb.ToString();
                            if (cur.Contains("OK") || cur.Contains("ERROR")) break;
                        }
                    }
                    catch { }
                    Thread.Sleep(50);
                }
                return sb.ToString();
            }
            catch
            {
                return "";
            }
            finally
            {
                if (sp != null)
                {
                    try { if (sp.IsOpen) sp.Close(); } catch { }
                    try { sp.Dispose(); } catch { }
                }
            }
        }

        private Dictionary<string, object> CheckSamsungFw(string modelRaw, string cscRaw)
        {
            string model = NormalizeModel(modelRaw);
            string csc = string.IsNullOrWhiteSpace(cscRaw) ? "XXV" : cscRaw.Trim().ToUpperInvariant();
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["model"] = model;
            res["csc"] = csc;
            res["downloadUrl"] = string.Format("https://samfw.com/firmware/{0}/{1}", model, csc);

            if (string.IsNullOrEmpty(model))
            {
                res["error"] = "Thieu ma model SM-xxxx";
                return res;
            }

            try
            {
                string fotaUrl = string.Format("https://fota-cloud-dn.ospserver.net/firmware/{0}/{1}/version.xml", csc, model);
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(fotaUrl);
                req.Method = "GET";
                req.UserAgent = "Kies2.0_FUS";
                req.Timeout = 7000;
                req.ReadWriteTimeout = 7000;

                string xmlText = "";
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                {
                    xmlText = sr.ReadToEnd();
                }

                XmlDocument doc = new XmlDocument();
                doc.LoadXml(xmlText);
                XmlNode latestNode = doc.SelectSingleNode("//firmware/version/latest");
                if (latestNode != null && !string.IsNullOrWhiteSpace(latestNode.InnerText))
                {
                    string rawVer = latestNode.InnerText.Trim();
                    string[] parts = rawVer.Split('/');
                    string ap = parts.Length > 0 ? parts[0].Trim() : rawVer;
                    string oAttr = (latestNode.Attributes != null && latestNode.Attributes["o"] != null)
                        ? latestNode.Attributes["o"].Value : "";

                    res["ok"] = true;
                    res["source"] = "samsung-fota";
                    res["latestBuild"] = ap;
                    res["fullVersion"] = rawVer;
                    res["bit"] = ExtractBitFromAp(ap);
                    res["os"] = MapOtaOsVersion(oAttr);
                }
            }
            catch (Exception ex)
            {
                res["fotaError"] = ex.Message;
            }

            Dictionary<string, object> local = FindLocalFirmware(model, res.ContainsKey("latestBuild") ? Convert.ToString(res["latestBuild"]) : "");
            object lf;
            if (local.TryGetValue("localFile", out lf) && lf != null)
            {
                res["localFile"] = lf;
            }
            return res;
        }

        private string MapOtaOsVersion(string oAttr)
        {
            int n;
            if (int.TryParse(oAttr, out n))
            {
                if (n >= 18) return "Android 16 \u00b7 One UI 8";
                if (n == 17) return "Android 15 \u00b7 One UI 7";
                if (n == 16) return "Android 14 \u00b7 One UI 6";
                if (n == 15) return "Android 13 \u00b7 One UI 5";
                if (n == 14) return "Android 12 \u00b7 One UI 4";
            }
            return "Samsung Official FOTA";
        }

        private Dictionary<string, object> FindLocalFirmware(string modelRaw, string build)
        {
            return FindLocalFirmware(modelRaw, build, "");
        }

        private Dictionary<string, object> FindLocalFirmware(string modelRaw, string build, string extraDir)
        {
            string model = NormalizeModel(modelRaw);
            string shortCode = model.StartsWith("SM-") ? model.Substring(3) : model;
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["model"] = model;
            res["downloading"] = false;

            if (string.IsNullOrEmpty(shortCode)) return res;

            List<string> dirs = new List<string>();
            if (!string.IsNullOrEmpty(extraDir)) dirs.Add(extraDir);
            if (!string.IsNullOrEmpty(_customSaveDir)) dirs.Add(_customSaveDir);
            dirs.Add(_fwDir);
            dirs.Add(_downloadsDir);
            FileInfo best = null;

            for (int dIdx = 0; dIdx < dirs.Count; dIdx++)
            {
                string dir = dirs[dIdx];
                if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) continue;
                try
                {
                    string[] files = Directory.GetFiles(dir, "*.*", SearchOption.TopDirectoryOnly);
                    for (int i = 0; i < files.Length; i++)
                    {
                        string fp = files[i];
                        string fn = Path.GetFileName(fp);
                        string upper = fn.ToUpperInvariant();
                        if (!upper.Contains(shortCode) && (string.IsNullOrEmpty(build) || !upper.Contains(build.ToUpperInvariant())))
                            continue;

                        if (upper.EndsWith(".CRDOWNLOAD") || upper.EndsWith(".PART") || upper.EndsWith(".TMP"))
                        {
                            res["downloading"] = true;
                            res["downloadingName"] = fn;
                            continue;
                        }
                        if (upper.EndsWith(".ZIP") || upper.EndsWith(".TAR.MD5"))
                        {
                            FileInfo fi = new FileInfo(fp);
                            if (fi.Length > 100 * 1024 * 1024)
                            {
                                if (best == null || fi.LastWriteTimeUtc > best.LastWriteTimeUtc)
                                {
                                    best = fi;
                                }
                            }
                        }
                    }
                }
                catch { }
            }

            if (best != null)
            {
                Dictionary<string, object> lf = new Dictionary<string, object>();
                lf["path"] = best.FullName;
                lf["name"] = best.Name;
                lf["size"] = best.Length;
                res["localFile"] = lf;
            }
            return res;
        }

        private Dictionary<string, object> PickFirmwareFile()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["cancelled"] = false;

            string selectedPath = "";
            Exception uiErr = null;
            ManualResetEvent done = new ManualResetEvent(false);

            Thread t = new Thread(delegate()
            {
                try
                {
                    Application.EnableVisualStyles();
                    using (Form owner = new Form())
                    using (OpenFileDialog dlg = new OpenFileDialog())
                    {
                        owner.TopMost = true;
                        owner.StartPosition = FormStartPosition.CenterScreen;
                        owner.ShowInTaskbar = false;
                        owner.Width = 1;
                        owner.Height = 1;
                        owner.Opacity = 0;

                        dlg.Title = "Chon goi Firmware Samsung (.zip hoac .tar.md5)";
                        dlg.Filter = "Firmware Samsung (*.zip;*.tar.md5;*.tar)|*.zip;*.tar.md5;*.tar|Tat ca file (*.*)|*.*";
                        dlg.InitialDirectory = Directory.Exists(_downloadsDir) ? _downloadsDir : _fwDir;
                        dlg.Multiselect = false;
                        if (dlg.ShowDialog(owner) == DialogResult.OK)
                        {
                            selectedPath = dlg.FileName;
                        }
                    }
                }
                catch (Exception ex) { uiErr = ex; }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            done.WaitOne(120000);

            if (uiErr != null)
            {
                res["error"] = uiErr.Message;
                return res;
            }
            if (string.IsNullOrEmpty(selectedPath))
            {
                res["cancelled"] = true;
                return res;
            }
            FileInfo fi = new FileInfo(selectedPath);
            res["ok"] = true;
            res["path"] = fi.FullName;
            res["name"] = fi.Name;
            res["size"] = fi.Length;
            return res;
        }

        private Dictionary<string, object> PickSaveLocation(string suggestedName)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["cancelled"] = false;

            string chosenPath = "";
            Exception uiErr = null;
            ManualResetEvent done = new ManualResetEvent(false);

            Thread t = new Thread(delegate()
            {
                try
                {
                    Application.EnableVisualStyles();
                    using (Form owner = new Form())
                    using (SaveFileDialog dlg = new SaveFileDialog())
                    {
                        owner.TopMost = true;
                        owner.StartPosition = FormStartPosition.CenterScreen;
                        owner.ShowInTaskbar = false;
                        owner.Width = 1;
                        owner.Height = 1;
                        owner.Opacity = 0;

                        dlg.Title = "Chon noi luu tru Firmware Samsung";
                        dlg.Filter = "Firmware Samsung (*.zip)|*.zip|Tat ca file (*.*)|*.*";
                        dlg.FileName = string.IsNullOrWhiteSpace(suggestedName) ? "Samsung_Firmware.zip" : suggestedName;
                        dlg.InitialDirectory = (!string.IsNullOrEmpty(_customSaveDir) && Directory.Exists(_customSaveDir))
                            ? _customSaveDir
                            : (Directory.Exists(_downloadsDir) ? _downloadsDir : _fwDir);
                        dlg.OverwritePrompt = false;
                        if (dlg.ShowDialog(owner) == DialogResult.OK)
                        {
                            chosenPath = dlg.FileName;
                        }
                    }
                }
                catch (Exception ex) { uiErr = ex; }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            done.WaitOne(120000);

            if (uiErr != null)
            {
                res["error"] = uiErr.Message;
                return res;
            }
            if (string.IsNullOrEmpty(chosenPath))
            {
                res["cancelled"] = true;
                return res;
            }
            string dir = Path.GetDirectoryName(chosenPath) ?? _fwDir;
            _customSaveDir = dir;
            try { if (!Directory.Exists(dir)) Directory.CreateDirectory(dir); } catch { }
            res["ok"] = true;
            res["path"] = chosenPath;
            res["dir"] = dir;
            res["name"] = Path.GetFileName(chosenPath);
            return res;
        }

        private Dictionary<string, object> RunDeviceAction(string action)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.adbPath))
            {
                res["ok"] = false;
                res["error"] = "Chua co adb.exe trong Bridge PC. Hay bam 'Cai tu dong ADB / Fastboot'.";
                return res;
            }
            string args = "";
            if (action == "reboot-download") args = "reboot download";
            else if (action == "reboot-fastboot") args = "reboot bootloader";
            else if (action == "reboot-system") args = "reboot";
            else if (action == "check-bootloader") return CheckBootloader();
            else if (action == "info" || action == "scan")
            {
                return DetectSamsung();
            }
            else
            {
                res["ok"] = false;
                res["error"] = "Lenh khong ho tro: " + action;
                return res;
            }
            string outTxt = RunCmd(tp.adbPath, args, 5000);
            res["ok"] = true;
            res["action"] = action;
            res["output"] = outTxt.Trim();
            return res;
        }

        private void AddFlashLog(string msg)
        {
            lock (_flashLock)
            {
                _flash.logs.Add(msg);
                if (_flash.logs.Count > 200) _flash.logs.RemoveAt(0);
            }
            Console.WriteLine("[FLASH] " + msg);
        }

        private Dictionary<string, object> StartSamsungFlash(Dictionary<string, object> body)
        {
            string model = NormalizeModel(GetStr(body, "model"));
            string build = GetStr(body, "build");
            string dataMode = GetStr(body, "dataMode");
            string localPath = GetStr(body, "localPath");

            lock (_flashLock)
            {
                if (_flash.running)
                {
                    Dictionary<string, object> busy = new Dictionary<string, object>();
                    busy["ok"] = false;
                    busy["error"] = "Dang co tien trinh Up ROM chay.";
                    return busy;
                }
                _flash = new FlashJobState();
                _flash.running = true;
                _flash.stageIdx = 0;
                _flash.partIdx = -1;
                _flash.pct = 5;
                _flash.stageMsg = "Dang kiem tra file ROM tren may tinh...";
            }

            Task.Run(delegate { ExecuteFlashPipeline(model, build, dataMode, localPath); });

            Dictionary<string, object> ok = new Dictionary<string, object>();
            ok["ok"] = true;
            ok["started"] = true;
            return ok;
        }

        private void ExecuteFlashPipeline(string model, string build, string dataMode, string localPath)
        {
            try
            {
                if (string.IsNullOrEmpty(localPath) || !File.Exists(localPath))
                {
                    FailFlash("Khong tim thay file ROM tren may tinh: " + localPath);
                    return;
                }

                AddFlashLog("Buoc 1/5: Kiem tra file ROM " + Path.GetFileName(localPath));
                SetFlashProgress(0, -1, 10, "—", "Dang kiem tra cong Download Mode...");

                // Stage 1: Ensure Download Mode
                Dictionary<string, object> dev = DetectSamsung();
                bool inDl = dev.ContainsKey("inDownloadMode") && (bool)dev["inDownloadMode"];
                if (!inDl)
                {
                    ToolPaths tp = LocateTools();
                    bool adbOk = dev.ContainsKey("adbReady") && (bool)dev["adbReady"] && !string.IsNullOrEmpty(tp.adbPath);
                    if (adbOk)
                    {
                        AddFlashLog("Dang tu dong khoi dong dien thoai vao Download Mode qua ADB...");
                        SetFlashProgress(1, 0, 16, "—", "Dang chuyen may vao Download Mode (ADB)...");
                        RunCmd(tp.adbPath, "reboot download", 4000);
                    }
                    else
                    {
                        AddFlashLog("Dang cho dien thoai vao Download Mode (Tat nguon -> Giu Vol+ va Vol- -> Cam cap)...");
                        SetFlashProgress(1, 0, 16, "—", "Cho cam may o che do Download Mode...");
                    }

                    DateTime waitEnd = DateTime.UtcNow.AddSeconds(adbOk ? 30 : 45);
                    while (DateTime.UtcNow < waitEnd)
                    {
                        if (_flash.aborted) { MarkAborted(); return; }
                        Thread.Sleep(1100);
                        Dictionary<string, object> cur = DetectSamsung();
                        if (cur.ContainsKey("inDownloadMode") && (bool)cur["inDownloadMode"])
                        {
                            inDl = true;
                            AddFlashLog("Da nhan Download Mode tai cong: " + Convert.ToString(cur["port"]));
                            break;
                        }
                    }
                    if (!inDl)
                    {
                        FailFlash("Het thoi gian cho Download Mode. Hay dua may vao Download Mode roi bam Bat dau lai.");
                        return;
                    }
                }
                else
                {
                    AddFlashLog("May dang san sang o Download Mode (" + Convert.ToString(dev["port"]) + ").");
                }

                if (_flash.aborted) { MarkAborted(); return; }

                // Stage 2: Extract ZIP -> BL / AP / CP / CSC
                SetFlashProgress(2, 0, 26, "140 MB/s", "Dang giai nen goi Firmware (.zip)...");
                string folderName = Regex.Replace((model + "_" + (string.IsNullOrEmpty(build) ? "STOCK" : build)), @"[^A-Za-z0-9_\-\.]", "_");
                string targetWork = Path.Combine(_workDir, folderName);
                Directory.CreateDirectory(targetWork);

                if (localPath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                {
                    string[] existingTar = Directory.GetFiles(targetWork, "*.tar*");
                    if (existingTar.Length == 0)
                    {
                        AddFlashLog("Giai nen " + Path.GetFileName(localPath) + " -> " + targetWork);
                        string tarExe = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "tar.exe");
                        if (File.Exists(tarExe))
                        {
                            ProcessStartInfo psi = new ProcessStartInfo();
                            psi.FileName = tarExe;
                            psi.Arguments = string.Format("-xf \"{0}\" -C \"{1}\"", localPath, targetWork);
                            psi.UseShellExecute = false;
                            psi.RedirectStandardError = true;
                            psi.CreateNoWindow = true;
                            using (Process p = Process.Start(psi))
                            {
                                lock (_flashLock) { _flash.activeProc = p; }
                                p.WaitForExit();
                                lock (_flashLock) { _flash.activeProc = null; }
                                if (_flash.aborted) { MarkAborted(); return; }
                                if (p.ExitCode != 0)
                                {
                                    FailFlash("Loi giai nen ZIP (tar exit " + p.ExitCode + ").");
                                    return;
                                }
                            }
                        }
                        else
                        {
                            ZipFile.ExtractToDirectory(localPath, targetWork);
                        }
                    }
                    else
                    {
                        AddFlashLog("Da co san cac file giai nen trong " + targetWork);
                    }
                }
                else
                {
                    targetWork = Path.GetDirectoryName(localPath);
                }

                string blFile = FindTarPrefix(targetWork, "BL_");
                string apFile = FindTarPrefix(targetWork, "AP_");
                string cpFile = FindTarPrefix(targetWork, "CP_");
                string cscFile = dataMode == "wipe"
                    ? (FindTarPrefix(targetWork, "CSC_") ?? FindTarPrefix(targetWork, "HOME_CSC_"))
                    : (FindTarPrefix(targetWork, "HOME_CSC_") ?? FindTarPrefix(targetWork, "CSC_"));

                if (string.IsNullOrEmpty(apFile))
                {
                    FailFlash("Khong tim thay file AP_*.tar.md5 sau khi giai nen trong: " + targetWork);
                    return;
                }

                AddFlashLog("Da chuan bi xong phan vung: BL=" + SafeName(blFile) + " | AP=" + SafeName(apFile) + " | CP=" + SafeName(cpFile) + " | CSC=" + SafeName(cscFile));

                // Stage 3: Execute odin4.exe
                ToolPaths toolsNow = LocateTools();
                if (string.IsNullOrEmpty(toolsNow.odin4Path))
                {
                    if (!string.IsNullOrEmpty(toolsNow.odin3Path))
                    {
                        try { Process.Start("explorer.exe", "\"" + targetWork + "\""); } catch { }
                        try { Process.Start(toolsNow.odin3Path); } catch { }
                        FailFlash("Da giai nen day du BL/AP/CP/CSC va mo Odin3 + thu muc ROM. Chep odin4.exe vao thu muc tools\\ neu muon nap khong can cua so Odin3.");
                        return;
                    }
                    FailFlash("Chua tim thay odin4.exe trong thu muc tools\\ cua Bridge PC! Hay chep odin4.exe vao: " + _toolsDir + " (Cac file ROM da duoc giai nen san tai: " + targetWork + ").");
                    return;
                }

                StringBuilder odinArgs = new StringBuilder();
                if (!string.IsNullOrEmpty(blFile)) odinArgs.AppendFormat(" -b \"{0}\"", blFile);
                if (!string.IsNullOrEmpty(apFile)) odinArgs.AppendFormat(" -a \"{0}\"", apFile);
                if (!string.IsNullOrEmpty(cpFile)) odinArgs.AppendFormat(" -c \"{0}\"", cpFile);
                if (!string.IsNullOrEmpty(cscFile)) odinArgs.AppendFormat(" -s \"{0}\"", cscFile);

                AddFlashLog("Chay Odin4: " + Path.GetFileName(toolsNow.odin4Path) + odinArgs.ToString());
                SetFlashProgress(3, 2, 48, "75 MB/s", "Dang nap Firmware qua Odin4 (Khong rut cap USB!)...");

                ProcessStartInfo oPsi = new ProcessStartInfo();
                oPsi.FileName = toolsNow.odin4Path;
                oPsi.Arguments = odinArgs.ToString().Trim();
                oPsi.UseShellExecute = false;
                oPsi.RedirectStandardOutput = true;
                oPsi.RedirectStandardError = true;
                oPsi.CreateNoWindow = true;

                using (Process op = Process.Start(oPsi))
                {
                    lock (_flashLock) { _flash.activeProc = op; }
                    op.OutputDataReceived += delegate(object s, DataReceivedEventArgs ev)
                    {
                        if (!string.IsNullOrEmpty(ev.Data)) AddFlashLog("odin4> " + ev.Data);
                    };
                    op.ErrorDataReceived += delegate(object s, DataReceivedEventArgs ev)
                    {
                        if (!string.IsNullOrEmpty(ev.Data)) AddFlashLog("odin4! " + ev.Data);
                    };
                    op.BeginOutputReadLine();
                    op.BeginErrorReadLine();

                    int fakeTick = 48;
                    while (!op.WaitForExit(900))
                    {
                        if (_flash.aborted)
                        {
                            try { op.Kill(); } catch { }
                            MarkAborted();
                            return;
                        }
                        if (fakeTick < 94) fakeTick += 2;
                        int pIdx = fakeTick < 65 ? 2 : (fakeTick < 82 ? 3 : 4);
                        SetFlashProgress(3, pIdx, fakeTick, "78 MB/s", "Dang nap phan vung Firmware Samsung qua USB...");
                    }
                    lock (_flashLock) { _flash.activeProc = null; }
                    if (op.ExitCode != 0)
                    {
                        FailFlash("Odin4 ket thuc voi ma loi " + op.ExitCode + ". Kiem tra lai cap USB / Binary Bit.");
                        return;
                    }
                }

                lock (_flashLock)
                {
                    _flash.running = false;
                    _flash.done = true;
                    _flash.pass = true;
                    _flash.stageIdx = 4;
                    _flash.partIdx = 5;
                    _flash.pct = 100;
                    _flash.speed = "0 MB/s";
                    _flash.stageMsg = "Hoan tat nap Firmware Samsung (PASS!)";
                }
                AddFlashLog("PASS! Da nap xong Firmware va khoi dong lai may.");
            }
            catch (Exception ex)
            {
                FailFlash("Loi he thong khi chay flash: " + ex.Message);
            }
        }

        private string FindTarPrefix(string dir, string prefix)
        {
            try
            {
                string[] files = Directory.GetFiles(dir, "*.tar*");
                for (int i = 0; i < files.Length; i++)
                {
                    if (Path.GetFileName(files[i]).StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                        return files[i];
                }
            }
            catch { }
            return null;
        }

        private string SafeName(string p) { return string.IsNullOrEmpty(p) ? "-" : Path.GetFileName(p); }

        private void SetFlashProgress(int stage, int part, int pct, string spd, string msg)
        {
            lock (_flashLock)
            {
                _flash.stageIdx = stage;
                _flash.partIdx = part;
                _flash.pct = pct;
                _flash.speed = spd;
                _flash.stageMsg = msg;
            }
        }

        private void FailFlash(string err)
        {
            lock (_flashLock)
            {
                _flash.running = false;
                _flash.done = true;
                _flash.pass = false;
                _flash.error = err;
                _flash.stageMsg = err;
            }
            AddFlashLog("LOI: " + err);
        }

        private void MarkAborted()
        {
            lock (_flashLock)
            {
                _flash.running = false;
                _flash.done = true;
                _flash.pass = false;
                _flash.error = "Da dung theo yeu cau nguoi dung.";
                _flash.stageMsg = "Da dung tien trinh";
            }
        }

        private Dictionary<string, object> GetFlashStatus()
        {
            lock (_flashLock)
            {
                Dictionary<string, object> res = new Dictionary<string, object>();
                res["running"] = _flash.running;
                res["done"] = _flash.done;
                res["pass"] = _flash.pass;
                res["error"] = _flash.error;
                res["stageIdx"] = _flash.stageIdx;
                res["partIdx"] = _flash.partIdx;
                res["pct"] = _flash.pct;
                res["speed"] = _flash.speed;
                res["stageMsg"] = _flash.stageMsg;
                res["logs"] = _flash.logs.ToArray();
                return res;
            }
        }

        private Dictionary<string, object> AbortFlash()
        {
            lock (_flashLock)
            {
                _flash.aborted = true;
                if (_flash.activeProc != null)
                {
                    try { _flash.activeProc.Kill(); } catch { }
                }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        private Dictionary<string, object> StartSetupAdb()
        {
            lock (_setupLock)
            {
                if (_setupRunning)
                {
                    Dictionary<string, object> b = new Dictionary<string, object>();
                    b["ok"] = true;
                    b["status"] = _setupStatus;
                    return b;
                }
                _setupRunning = true;
                _setupStatus = "downloading";
            }

            Task.Run(delegate()
            {
                try
                {
                    string zipPath = Path.Combine(_toolsDir, "platform-tools-latest-windows.zip");
                    using (WebClient wc = new WebClient())
                    {
                        wc.DownloadFile("https://dl.google.com/android/repository/platform-tools-latest-windows.zip", zipPath);
                    }
                    string ptDir = Path.Combine(_toolsDir, "platform-tools");
                    if (Directory.Exists(ptDir)) { try { Directory.Delete(ptDir, true); } catch { } }
                    ZipFile.ExtractToDirectory(zipPath, _toolsDir);
                    try { File.Delete(zipPath); } catch { }
                    lock (_setupLock) { _setupStatus = "ready"; }
                    Console.WriteLine("[OK] Da cai dat xong Google Platform-Tools (ADB & Fastboot) vao: " + _toolsDir);
                }
                catch (Exception ex)
                {
                    lock (_setupLock) { _setupStatus = "error:" + ex.Message; }
                    Console.WriteLine("[ERR] Setup ADB failed: " + ex.Message);
                }
                finally
                {
                    lock (_setupLock) { _setupRunning = false; }
                }
            });

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["status"] = "downloading";
            return res;
        }
    }
}
'@

Add-Type -TypeDefinition $csharpSource -ReferencedAssemblies @(
  'System.dll',
  'System.Core.dll',
  'System.Management.dll',
  'System.Web.Extensions.dll',
  'System.Windows.Forms.dll',
  'System.Drawing.dll',
  'System.Xml.dll',
  'System.IO.Compression.dll',
  'System.IO.Compression.FileSystem.dll'
)

$srv = New-Object TTMobileBridge.BridgeServer($Port, $baseDir)
try {
  if ($NoTray) {
    $srv.StartBlocking()
  } else {
    $srv.RunWithTray()
  }
} finally {
  $srv.Stop()
}
