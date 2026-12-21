// 拖文件过边缘：安装版主程序是管理员身份，Windows 不让资源管理器（普通身份）把文件拖给管理员窗口（12-21 实测拖不进）。
// 所以主程序以「桌面用户的普通身份」再起一个小进程（--drop-helper），蓝条由它显示、由它接文件，接到的路径经管道交回主程序发给 Mac。
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace DuoInput
{
    public static class DropHelper
    {
        static string PipeName { get { return "DuoInput-drop-" + Process.GetCurrentProcess().SessionId; } }

        // ================= 主程序这边 =================
        static PipeStream conn; static StreamWriter w; static readonly object wg = new object();
        static int helperPid;
        public static bool Connected { get { return conn != null; } }

        public static void StartInMain()
        {
            if (!Paths.Elevated) return;
            Thread t = new Thread(ServerLoop); t.IsBackground = true; t.Name = "drop-helper"; t.Start();
        }

        // 管道由小进程（普通身份）开、主程序去连：管理员进程开的管道普通进程常常连不进（完整性级别），反过来没问题。
        // 主程序只认「自己拉起的那个 PID」开的管道，防别的程序抢注同名管道骗文件路径。
        static void ServerLoop()
        {
            while (true)
            {
                NamedPipeClientStream cli = null;
                try
                {
                    if (!HelperAlive()) { Launch(); Thread.Sleep(800); }
                    if (!HelperAlive()) { Thread.Sleep(15000); continue; }
                    cli = new NamedPipeClientStream(".", PipeName, PipeDirection.InOut, PipeOptions.Asynchronous); // 必须异步：同步句柄上一边在读、另一边写会被卡住（12-21 卡死过钩子线程）
                    cli.Connect(5000);
                    uint spid;
                    if (!GetNamedPipeServerProcessId(cli.SafePipeHandle.DangerousGetHandle(), out spid) || spid != (uint)helperPid)
                    { Log.W("拖放管道的主人不对（PID " + spid + "），不用"); cli.Dispose(); Thread.Sleep(5000); continue; }
                    StreamReader r = new StreamReader(cli, new UTF8Encoding(false));
                    lock (wg) { conn = cli; w = new StreamWriter(cli, new UTF8Encoding(false)); w.AutoFlush = true; }
                    Log.I("拖放小窗口接上了（普通身份，PID " + spid + "）");
                    System.Collections.Generic.List<string> files = new System.Collections.Generic.List<string>();
                    string line;
                    while ((line = r.ReadLine()) != null)
                    {
                        if (line.StartsWith("F\t")) files.Add(line.Substring(2));
                        else if (line == "E") { if (files.Count > 0) { Log.I("拖放小窗口接到 " + files.Count + " 项"); Clip.SendDrop(files.ToArray()); } files = new System.Collections.Generic.List<string>(); }
                    }
                }
                catch (Exception e) { Log.W("拖放管道：" + e.Message); }
                lock (wg) { conn = null; w = null; }
                try { if (cli != null) cli.Dispose(); } catch { }
                Thread.Sleep(2000);
            }
        }
        static bool HelperAlive()
        {
            if (helperPid == 0) return false;
            try { Process p = Process.GetProcessById(helperPid); return !p.HasExited; } catch { return false; }
        }

        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetNamedPipeServerProcessId(IntPtr pipe, out uint pid);
        [DllImport("user32.dll")] static extern IntPtr GetShellWindow();
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool CreateProcessWithTokenW(IntPtr tok, uint logonFlags, string app, string cmd, uint flags, IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);

        /// 借桌面（explorer.exe）的身份起小进程，它就是普通权限
        static void Launch()
        {
            uint pid; IntPtr shell = GetShellWindow();
            if (shell == IntPtr.Zero || GetWindowThreadProcessId(shell, out pid) == 0) { Log.W("找不到桌面进程，拖放小窗口先不起"); return; }
            IntPtr hp = OpenProcess(0x400, false, pid); // PROCESS_QUERY_INFORMATION
            if (hp == IntPtr.Zero) { Log.W("打不开桌面进程 " + Marshal.GetLastWin32Error()); return; }
            IntPtr tok = IntPtr.Zero, dup = IntPtr.Zero;
            try
            {
                if (!Native.OpenProcessToken(hp, 0x2, out tok)) { Log.W("拿不到桌面身份 " + Marshal.GetLastWin32Error()); return; } // TOKEN_DUPLICATE
                if (!Native.DuplicateTokenEx(tok, 0x18B, IntPtr.Zero, 2, 1, out dup)) { Log.W("复制桌面身份失败 " + Marshal.GetLastWin32Error()); return; }
                string exe = Process.GetCurrentProcess().MainModule.FileName;
                STARTUPINFO si = new STARTUPINFO(); si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
                PROCESS_INFORMATION pi;
                if (!CreateProcessWithTokenW(dup, 0, exe, "\"" + exe + "\" --drop-helper", 0, IntPtr.Zero, Path.GetDirectoryName(exe), ref si, out pi))
                { Log.W("起拖放小窗口失败 " + Marshal.GetLastWin32Error()); return; }
                Native.CloseHandle(pi.hThread); Native.CloseHandle(pi.hProcess);
                helperPid = pi.dwProcessId;
                Log.I("拖放小窗口已起（普通身份，PID " + helperPid + "）");
            }
            finally
            {
                if (dup != IntPtr.Zero) Native.CloseHandle(dup);
                if (tok != IntPtr.Zero) Native.CloseHandle(tok);
                Native.CloseHandle(hp);
            }
        }

        // 钩子线程里绝不直接写管道：排进队列，由单独的线程写
        static readonly System.Collections.Concurrent.BlockingCollection<string> outQ = new System.Collections.Concurrent.BlockingCollection<string>(64);
        static Thread writer;
        static bool Send(string s)
        {
            if (conn == null) return false;
            if (writer == null) lock (wg) if (writer == null)
                {
                    writer = new Thread(delegate ()
                    {
                        foreach (string m in outQ.GetConsumingEnumerable())
                        {
                            StreamWriter ww; lock (wg) ww = w;
                            if (ww == null) continue;
                            try { ww.WriteLine(m); } catch (Exception e) { Log.W("拖放管道写失败：" + e.Message); }
                        }
                    });
                    writer.IsBackground = true; writer.Name = "drop-writer"; writer.Start();
                }
            return outQ.TryAdd(s);
        }

        /// 有小窗口就让它显示蓝条（返回 true）；没有就由主程序自己显示（老办法）
        public static bool Show(Rectangle b, Side side) { return Send("S\t" + b.X + "\t" + b.Y + "\t" + b.Width + "\t" + b.Height + "\t" + (int)side); }
        public static void HideSoon() { Send("H"); }

        // ================= 小进程这边（普通身份） =================
        public static int RunHelper()
        {
            Log.Name = "drop-helper";
            bool created; Mutex single = new Mutex(true, "Local\\DuoInput-drop-helper", out created);
            if (!created) return 1;
            Application.EnableVisualStyles();
            Form host = new Form(); IntPtr force = host.Handle; // 只为在 UI 线程上 Invoke
            NamedPipeServerStream p = new NamedPipeServerStream(PipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
            IAsyncResult ar = p.BeginWaitForConnection(null, null);
            if (!ar.AsyncWaitHandle.WaitOne(30000)) { Log.W("主程序 30 秒没来连，退出"); return 2; }
            p.EndWaitForConnection(ar);
            StreamWriter pw = new StreamWriter(p, new UTF8Encoding(false)); pw.AutoFlush = true; object pg = new object();
            DropStrip.OnFiles = delegate (string[] files)
            {
                Log.I("蓝条接到 " + files.Length + " 项");
                lock (pg) { try { foreach (string f in files) pw.WriteLine("F\t" + f); pw.WriteLine("E"); } catch (Exception e) { Log.W("交回主程序失败：" + e.Message); } }
            };
            Thread rd = new Thread(delegate ()
            {
                StreamReader r = new StreamReader(p, new UTF8Encoding(false)); string line;
                try
                {
                    while ((line = r.ReadLine()) != null)
                    {
                        string[] a = line.Split('\t');
                        if (a[0] == "S" && a.Length >= 6)
                        {
                            Rectangle b = new Rectangle(int.Parse(a[1]), int.Parse(a[2]), int.Parse(a[3]), int.Parse(a[4])); Side side = (Side)int.Parse(a[5]);
                            host.BeginInvoke((MethodInvoker)delegate { DropStrip.ShowRect(b, side); Log.I("显示蓝条 " + b); });
                        }
                        else if (a[0] == "H") host.BeginInvoke((MethodInvoker)delegate { DropStrip.HideLater(); });
                    }
                }
                catch { }
                host.BeginInvoke((MethodInvoker)delegate { Application.ExitThread(); }); // 主程序没了就退，它会重新拉起
            });
            rd.IsBackground = true; rd.Start();
            Log.I("拖放小窗口开始");
            Application.Run();
            GC.KeepAlive(single);
            return 0;
        }
    }
}
