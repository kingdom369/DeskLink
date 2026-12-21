// 设置、信任列表、日志
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Web.Script.Serialization;

namespace DuoInput
{
    /// 普通权限（开发/直接双击）：配置在 %APPDATA%，日志和缓存在 %LOCALAPPDATA%。
    /// 管理员权限（安装版）：全部放 %ProgramData%\DuoInput，目录只有管理员能写——
    /// 防止普通程序改信任列表/地址/调试开关，借管理员身份往 UAC 弹窗注入或写任意文件。
    public static class Paths
    {
        public static readonly bool Elevated = SystemHelper.IsElevated();
        public static string UserRoaming { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "DuoInput"); } }
        public static string Secure { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "DuoInput"); } }
        public static string Roaming { get { return Elevated ? Secure : UserRoaming; } }
        public static string Local { get { return Elevated ? Secure : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DuoInput"); } }
        public static string SettingsFile { get { return Path.Combine(Roaming, "settings.json"); } }
        public static string TrustedFile { get { return Path.Combine(Roaming, "trusted.json"); } }
        public static string IdentityFile { get { return Path.Combine(Roaming, "identity.bin"); } }
        public static string LogDir { get { return Path.Combine(Local, "logs"); } }
        public static string ClipDir { get { return Path.Combine(Local, "clip"); } }
        public static string Downloads { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads"); } }
        public static string DebugFlag { get { return Path.Combine(Secure, "debug.enable"); } }

        /// 管理员身份时：确保目录属主是管理员/SYSTEM、普通用户只能读；不对就挪走重建
        public static void EnsureSecureDir(string dir)
        {
            var admins = new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.BuiltinAdministratorsSid, null);
            var system = new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.LocalSystemSid, null);
            var users = new System.Security.Principal.SecurityIdentifier(System.Security.Principal.WellKnownSidType.BuiltinUsersSid, null);
            if (Directory.Exists(dir))
            {
                bool ok = (new DirectoryInfo(dir).Attributes & FileAttributes.ReparsePoint) == 0;
                if (ok)
                {
                    var sec = Directory.GetAccessControl(dir);
                    var owner = (System.Security.Principal.SecurityIdentifier)sec.GetOwner(typeof(System.Security.Principal.SecurityIdentifier));
                    ok = owner == admins || owner == system;
                    const System.Security.AccessControl.FileSystemRights W = System.Security.AccessControl.FileSystemRights.WriteData | System.Security.AccessControl.FileSystemRights.AppendData |
                        System.Security.AccessControl.FileSystemRights.Delete | System.Security.AccessControl.FileSystemRights.ChangePermissions | System.Security.AccessControl.FileSystemRights.TakeOwnership |
                        System.Security.AccessControl.FileSystemRights.WriteAttributes | System.Security.AccessControl.FileSystemRights.DeleteSubdirectoriesAndFiles;
                    foreach (System.Security.AccessControl.FileSystemAccessRule r in sec.GetAccessRules(true, true, typeof(System.Security.Principal.SecurityIdentifier)))
                    {
                        var sid = (System.Security.Principal.SecurityIdentifier)r.IdentityReference;
                        if (r.AccessControlType == System.Security.AccessControl.AccessControlType.Allow && sid != admins && sid != system && (r.FileSystemRights & W) != 0) { ok = false; break; }
                    }
                }
                if (ok) return;
                string bad = dir + ".untrusted-" + DateTime.Now.ToString("yyyyMMddHHmmss");
                Directory.Move(dir, bad);
            }
            var ds = new System.Security.AccessControl.DirectorySecurity();
            ds.SetAccessRuleProtection(true, false);
            ds.SetOwner(admins);
            var inh = System.Security.AccessControl.InheritanceFlags.ContainerInherit | System.Security.AccessControl.InheritanceFlags.ObjectInherit;
            ds.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(system, System.Security.AccessControl.FileSystemRights.FullControl, inh, System.Security.AccessControl.PropagationFlags.None, System.Security.AccessControl.AccessControlType.Allow));
            ds.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(admins, System.Security.AccessControl.FileSystemRights.FullControl, inh, System.Security.AccessControl.PropagationFlags.None, System.Security.AccessControl.AccessControlType.Allow));
            ds.AddAccessRule(new System.Security.AccessControl.FileSystemAccessRule(users, System.Security.AccessControl.FileSystemRights.ReadAndExecute, inh, System.Security.AccessControl.PropagationFlags.None, System.Security.AccessControl.AccessControlType.Allow));
            Directory.CreateDirectory(dir, ds);
        }
    }

    public sealed class Settings
    {
        public string peerSide = "right";       // Mac 在笔记本的哪边
        public long layoutRev = 0;
        public bool swapCtrlCmd = true;
        public double mouseSpeed = 1.0;
        public double scrollSpeed = 1.0;
        public bool invertScrollV = false;
        public bool invertScrollH = false;
        public bool blockCorners = true;
        public string crossModifier = "none";   // none / shift / ctrl / alt
        public bool clipText = true, clipImage = true, clipFiles = true;
        public long fileLimitMB = 4096;
        public List<string> peerAddrs = new List<string>(); // 第一次运行为空：打开设置让用户填 Mac 菜单栏里显示的地址
        public bool debugPort = false;
        public int port = 24810;

        static readonly object Gate = new object();
        public static Settings Current;

        public static Settings Load()
        {
            lock (Gate)
            {
                try
                {
                    if (File.Exists(Paths.SettingsFile))
                    {
                        Settings s = new JavaScriptSerializer().Deserialize<Settings>(File.ReadAllText(Paths.SettingsFile, Encoding.UTF8));
                        if (s != null)
                        {
                            if (s.peerAddrs == null) s.peerAddrs = new List<string>();
                            if (Array.IndexOf(new string[] { "left", "right", "top", "bottom" }, s.peerSide) < 0) s.peerSide = "right";
                            Current = s; s.Save(); return s;
                        }
                    }
                }
                catch (Exception e) { Log.W("设置文件读不了，用默认值：" + e.Message); }
                Current = new Settings(); Current.Save(); return Current;
            }
        }

        public void Save()
        {
            lock (Gate)
            {
                Directory.CreateDirectory(Paths.Roaming);
                string tmp = Paths.SettingsFile + ".tmp";
                File.WriteAllText(tmp, new JavaScriptSerializer().Serialize(this), new UTF8Encoding(false));
                if (File.Exists(Paths.SettingsFile)) File.Replace(tmp, Paths.SettingsFile, null);
                else File.Move(tmp, Paths.SettingsFile);
            }
        }

        [ScriptIgnore] public Side PeerSide { get { return Screens.ParseSide(peerSide); } }
    }

    public sealed class TrustedPeer { public string id; public string name; public string os; }

    public static class Trust
    {
        static readonly object Gate = new object();

        public static List<TrustedPeer> All()
        {
            lock (Gate)
            {
                try { if (File.Exists(Paths.TrustedFile)) return new JavaScriptSerializer().Deserialize<List<TrustedPeer>>(File.ReadAllText(Paths.TrustedFile, Encoding.UTF8)) ?? new List<TrustedPeer>(); }
                catch (Exception e) { Log.W("信任列表读不了：" + e.Message); }
                return new List<TrustedPeer>();
            }
        }

        public static bool Has(string idB64) { foreach (TrustedPeer p in All()) if (p.id == idB64) return true; return false; }

        public static void Add(string idB64, string name, string os)
        {
            lock (Gate)
            {
                List<TrustedPeer> l = All();
                l.RemoveAll(delegate (TrustedPeer p) { return p.id == idB64; });
                TrustedPeer t = new TrustedPeer(); t.id = idB64; t.name = name; t.os = os; l.Add(t);
                Directory.CreateDirectory(Paths.Roaming);
                File.WriteAllText(Paths.TrustedFile, new JavaScriptSerializer().Serialize(l), new UTF8Encoding(false));
            }
        }

        public static void Clear() { lock (Gate) { if (File.Exists(Paths.TrustedFile)) File.Delete(Paths.TrustedFile); } }
    }

    public static class Log
    {
        static readonly object Gate = new object();
        static string file;
        public static string Name = "duoinput";
        public static string Dir;   // SYSTEM 身份的进程把日志写到安装目录
        // 写日志走队列 + 后台线程：钩子回调里也可能打日志，不能让它碰磁盘
        static readonly System.Collections.Concurrent.BlockingCollection<string> q = new System.Collections.Concurrent.BlockingCollection<string>(10000);
        static System.Threading.Thread writer;

        static void Write(string level, string msg)
        {
            if (writer == null)
                lock (Gate)
                    if (writer == null)
                    {
                        writer = new System.Threading.Thread(Drain); writer.IsBackground = true; writer.Name = "log"; writer.Start();
                    }
            q.TryAdd(DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + " " + level + " " + msg + "\r\n");
        }

        static void Drain()
        {
            foreach (string first in q.GetConsumingEnumerable())
            {
                StringBuilder sb = new StringBuilder(first); string more;
                while (sb.Length < 65536 && q.TryTake(out more)) sb.Append(more);
                try
                {
                    if (file == null) { string d = Dir ?? Paths.LogDir; Directory.CreateDirectory(d); file = Path.Combine(d, Name + ".log"); }
                    FileInfo fi = new FileInfo(file);
                    if (fi.Exists && fi.Length > 5 * 1024 * 1024)
                    {
                        for (int i = 2; i >= 1; i--) { string a = file + "." + i, b = file + "." + (i + 1); if (File.Exists(b)) File.Delete(b); if (File.Exists(a)) File.Move(a, b); }
                        File.Move(file, file + ".1");
                    }
                    File.AppendAllText(file, sb.ToString(), Encoding.UTF8);
                }
                catch { }
            }
        }

        /// 退出前把队列里的日志写完（最多等 1 秒）
        public static void Flush() { for (int i = 0; i < 20 && q.Count > 0; i++) System.Threading.Thread.Sleep(50); }

        public static void I(string m) { Write("INFO", m); }
        public static void W(string m) { Write("WARN", m); }
        public static void E(string m) { Write("ERR ", m); }
    }
}
