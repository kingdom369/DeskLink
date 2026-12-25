using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

namespace DuoInput
{
    public static class Program
    {
        static Mutex single;

        [STAThread]
        public static int Main(string[] args)
        {
            string a0 = args.Length > 0 ? args[0] : "";
            switch (a0)
            {
                case "--selftest":
                    {
                        string vec = args.Length > 1 ? args[1] : Path.Combine(AppDomain.CurrentDomain.BaseDirectory, @"..\protocol\test-vectors.json");
                        File.WriteAllText(args.Length > 2 ? args[2] : "selftest.txt", SelfTest.Run(vec), new UTF8Encoding(false));
                        return 0;
                    }
                case "--print-identity":
                    {
                        Identity id = Identity.LoadOrCreate(Paths.IdentityFile);
                        string outp = args.Length > 1 ? args[1] : null;
                        string s = Convert.ToBase64String(id.Pub);
                        if (outp != null) File.WriteAllText(outp, s, new UTF8Encoding(false)); else MessageBox.Show(s);
                        return 0;
                    }
                case "--trust":
                    SecureDirFirst();
                    if (args.Length < 4) return 2;
                    Trust.Add(args[1], args[2], args[3]); return 0;
                case "--install": SecureDirFirst(); Log.Name = "install"; return SystemHelper.Install();
                case "--uninstall": SecureDirFirst(); Log.Name = "install"; return SystemHelper.Uninstall();
                case "--system-launcher": Log.Dir = SystemLogDir(); Log.Name = "system-launcher"; return SystemHelper.Launcher();
                case "--injector": Log.Dir = SystemLogDir(); Log.Name = "injector"; return SystemHelper.Injector();
                case "--drop-helper": return DropHelper.RunHelper();
            }
            return RunApp(Array.IndexOf(args, "--debug") >= 0);
        }

        // SYSTEM 身份的进程把日志写在安装目录（只有管理员能写），不写普通用户能抢先建目录的地方
        static string SystemLogDir() { return Path.Combine(SystemHelper.InstallDir, "logs"); }

        static void SecureDirFirst() { if (Paths.Elevated) { try { Paths.EnsureSecureDir(Paths.Secure); } catch (Exception e) { MessageBox.Show("配置目录不安全且无法修复：" + e.Message); Environment.Exit(3); } } }

        /// 调试口：普通权限随便开；管理员权限（安装版）只有管理员建了 debug.enable 才允许
        public static bool DebugAllowed { get { return !Paths.Elevated || File.Exists(Paths.DebugFlag); } }

        static int RunApp(bool debug)
        {
            bool created;
            single = new Mutex(true, "Local\\DuoInput-main", out created);
            if (!created) return 1;
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.ThreadException += delegate (object s, ThreadExceptionEventArgs e) { Log.E("UI 线程异常：" + e.Exception); };
            AppDomain.CurrentDomain.UnhandledException += delegate (object s, UnhandledExceptionEventArgs e) { Log.E("未处理异常：" + e.ExceptionObject); Controller.RestoreCursors(); };

            SecureDirFirst();
            Settings s0 = Settings.Load();
            Log.I("启动 DuoInput，" + (SystemHelper.IsElevated() ? "管理员" : "普通") + "权限，Mac 在 " + s0.peerSide + "，地址 " + string.Join(", ", s0.peerAddrs.ToArray()));
            Peer.Me = Identity.LoadOrCreate(Paths.IdentityFile);
            Tray.Init();
            Clip.Init();
            Files.Start();
            Controller.Start();
            Inject.StartProbe();         // 一启动就接上 SYSTEM 注入小助手
            SecureInput.StartInMain();   // 锁屏/UAC 界面上的键鼠也能推过去
            DropHelper.StartInMain();    // 拖文件过边缘：蓝条交给普通身份的小窗口
            Peer.AskPair = Tray.AskPair;
            Peer.StatusChanged = Tray.Refresh;
            Peer.Start();
            if ((debug || s0.debugPort) && DebugAllowed) DebugPort.Start();
            if (s0.peerAddrs.Count == 0)   // 第一次用：还不知道 Mac 在哪
            {
                Tray.Ui(delegate { SettingsForm.ShowOnce(); });
                Tray.Notify("第一次使用：在设置里填上 Mac 的地址（Mac 菜单栏 DeskLink 菜单里写着「本机地址」）");
            }

            SystemEvents.SessionSwitch += delegate (object s, SessionSwitchEventArgs e)
            {
                if (e.Reason == SessionSwitchReason.SessionLock)
                {
                    Log.I("本机锁屏");
                    if (Peer.Mode == Mode.Remote) Controller.ForceLocal("本机锁屏");
                    Receiver.ReleaseAll();   // 被控时保持被控（Mac 要能在锁屏界面输密码），只松开键
                    Controller.ClearKeys();
                }
                else if (e.Reason == SessionSwitchReason.SessionUnlock) { Log.I("本机解锁"); Controller.ClearKeys(); }
            };
            SystemEvents.PowerModeChanged += delegate (object s, PowerModeChangedEventArgs e)
            {
                if (e.Mode == PowerModes.Resume) { Log.I("唤醒，重连"); Receiver.ReleaseAll(); Connection c = Peer.Main; if (c != null) c.Close("唤醒后重连"); }
            };
            SystemEvents.DisplaySettingsChanged += delegate { Log.I("显示器设置变了"); };
            Application.ApplicationExit += delegate
            {
                Controller.RestoreCursors(); Receiver.ReleaseAll(); Peer.Stop(); Tray.Dispose(); DebugPort.Stop();
                Log.I("退出"); Log.Flush();
            };
            Application.Run();
            return 0;
        }
    }
}
