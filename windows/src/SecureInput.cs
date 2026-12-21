// 锁屏 / UAC 时的键鼠：这时输入都在安全桌面（Winlogon）上，主程序的钩子收不到。
// 注入小助手（SYSTEM）在安全桌面上另装一对钩子，把事件经管道转给主程序；主程序照常判断穿越、转发给 Mac，
// 并告诉小助手「现在在控 Mac，吞掉」。
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;

namespace DuoInput
{
    public static class SecureInput
    {
        public const string PipeName = "DuoInput-events";
        const int RecSize = 33; // u8 kind + 8 × i32

        // ================= 小助手这边 =================
        public static volatile bool Swallow;
        static readonly Queue<byte[]> q = new Queue<byte[]>();
        static readonly object qg = new object();
        static volatile bool clientOn;
        static volatile uint hookTid;
        static readonly ManualResetEvent ready = new ManualResetEvent(false);
        static LowLevelProc mouseProc = MouseHook, keyProc = KeyHook; // 静态持有防 GC

        public static void StartInInjector()
        {
            Thread w = new Thread(Watch); w.IsBackground = true; w.Name = "secure-watch"; w.SetApartmentState(ApartmentState.MTA); w.Start();
            Thread p = new Thread(Writer); p.IsBackground = true; p.Name = "secure-pipe"; p.Start();
        }

        static int lastErr;
        static string InputDesktopName()
        {
            IntPtr h = Native.OpenInputDesktop(0, false, 0x10000000); // 和注入线程一样用 GENERIC_ALL（实测只读权限锁屏时会打不开）
            if (h == IntPtr.Zero) { lastErr = Marshal.GetLastWin32Error(); return null; }
            try { StringBuilder sb = new StringBuilder(256); int need; Native.GetUserObjectInformation(h, 2, sb, sb.Capacity * 2, out need); return sb.ToString(); }
            finally { Native.CloseDesktop(h); }
        }

        /// 每 200ms 看一眼当前输入桌面：不是 Default（锁屏、UAC、Ctrl+Alt+Del 界面）就在那个桌面上开一个钩子线程
        static void Watch()
        {
            Thread th = null; string on = null, seen = "";
            while (true)
            {
                try
                {
                    string name = InputDesktopName();
                    if (name != seen) { Log.I("输入桌面：" + (name ?? ("查不到（" + lastErr + "）"))); seen = name; }
                    if (name == null) { Thread.Sleep(200); continue; } // 查不到（切换中/没权限）就保持现状，别把钩子撤了
                    bool secure = !string.Equals(name, "Default", StringComparison.OrdinalIgnoreCase);
                    if (th != null && !th.IsAlive) { th = null; on = null; }
                    if (th != null && (!secure || name != on))
                    {
                        Native.PostThreadMessage(hookTid, Native.WM_QUIT, IntPtr.Zero, IntPtr.Zero);
                        th.Join(2000); th = null; on = null;
                    }
                    if (secure && th == null)
                    {
                        on = name; string n2 = name;
                        th = new Thread(delegate () { HookThread(n2); }); th.IsBackground = true; th.Name = "secure-hooks"; th.Priority = ThreadPriority.Highest;
                        th.SetApartmentState(ApartmentState.MTA); ready.Reset(); th.Start();
                        ready.WaitOne(3000); // 等钩子线程拿到线程号、建好消息队列，之后才能可靠地发 WM_QUIT
                    }
                }
                catch (Exception e) { Log.W("安全桌面巡视出错：" + e.Message); }
                Thread.Sleep(200);
            }
        }

        [DllImport("user32.dll")] static extern bool PeekMessage(out MSG msg, IntPtr hwnd, uint min, uint max, uint remove);
        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr OpenDesktop(string name, uint flags, bool inherit, uint access);

        static void HookThread(string desk)
        {
            hookTid = Native.GetCurrentThreadId();
            MSG peek; PeekMessage(out peek, IntPtr.Zero, 0, 0, 0); // 先建好消息队列
            IntPtr h = OpenDesktop(desk, 0, false, 0x10000000);
            if (h == IntPtr.Zero) { Log.W("打不开桌面 " + desk + "：" + Marshal.GetLastWin32Error()); ready.Set(); Thread.Sleep(1000); return; }
            IntPtr hm = IntPtr.Zero, hk = IntPtr.Zero;
            try
            {
                if (!Native.SetThreadDesktop(h)) { Log.W("钩子线程切桌面失败 " + Marshal.GetLastWin32Error()); ready.Set(); Thread.Sleep(1000); return; }
                IntPtr mod = Native.GetModuleHandle(null);
                hm = Native.SetWindowsHookEx(Native.WH_MOUSE_LL, mouseProc, mod, 0);
                hk = Native.SetWindowsHookEx(Native.WH_KEYBOARD_LL, keyProc, mod, 0);
                Log.I("安全桌面 " + desk + " 上装好钩子：mouse=" + hm + " key=" + hk);
                ready.Set();
                MSG msg;
                while (Native.GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) { Native.TranslateMessage(ref msg); Native.DispatchMessage(ref msg); }
            }
            finally
            {
                if (hm != IntPtr.Zero) Native.UnhookWindowsHookEx(hm);
                if (hk != IntPtr.Zero) Native.UnhookWindowsHookEx(hk);
                Native.CloseDesktop(h);
                Log.I("安全桌面 " + desk + " 钩子撤掉");
            }
        }

        static void Enqueue(byte[] r)
        {
            if (!clientOn) return; // 主程序没接上就不攒（里面可能是密码）
            lock (qg) { if (q.Count < 2000) q.Enqueue(r); Monitor.Pulse(qg); }
        }

        static byte[] Rec(int kind, int a, int b, int c, int d, int e, int f, int g, int h)
        {
            byte[] r = new byte[RecSize]; r[0] = (byte)kind;
            int[] v = { a, b, c, d, e, f, g, h };
            for (int i = 0; i < 8; i++) Bytes.PutU32(r, 1 + i * 4, unchecked((uint)v[i]));
            return r;
        }

        static IntPtr MouseHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0)
            {
                try
                {
                    MSLLHOOKSTRUCT m = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));
                    if (m.dwExtraInfo != Native.MAGIC)
                    {
                        POINT cur; Native.GetCursorPos(out cur);
                        int vw = Native.GetSystemMetrics(Native.SM_CXVIRTUALSCREEN), vh = Native.GetSystemMetrics(Native.SM_CYVIRTUALSCREEN);
                        Enqueue(Rec(1, wParam.ToInt32(), m.pt.X, m.pt.Y, unchecked((int)m.mouseData), unchecked((int)m.flags), cur.X, cur.Y, (vw << 16) | (vh & 0xFFFF)));
                        if (Swallow && clientOn && (m.flags & Native.LLMHF_INJECTED) == 0) return new IntPtr(1);
                    }
                }
                catch { }
            }
            return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
        }

        static IntPtr KeyHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0)
            {
                try
                {
                    KBDLLHOOKSTRUCT k = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
                    if (k.dwExtraInfo != Native.MAGIC)
                    {
                        Enqueue(Rec(2, unchecked((int)k.vkCode), unchecked((int)k.scanCode), unchecked((int)k.flags), 0, 0, 0, 0, 0));
                        if (Swallow && clientOn && (k.flags & Native.LLKHF_INJECTED) == 0) return new IntPtr(1);
                    }
                }
                catch { }
            }
            return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
        }

        /// 管道服务端：只让 SYSTEM 和管理员连（主程序是管理员）；主程序那边还会核对服务端是安装目录的 exe
        static void Writer()
        {
            PipeSecurity ps = new PipeSecurity();
            ps.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null), PipeAccessRights.FullControl, AccessControlType.Allow));
            ps.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null), PipeAccessRights.ReadWrite, AccessControlType.Allow));
            while (true)
            {
                try
                {
                    using (NamedPipeServerStream srv = new NamedPipeServerStream(PipeName, PipeDirection.Out, 1, PipeTransmissionMode.Byte, PipeOptions.None, 4096, 4096, ps))
                    {
                        srv.WaitForConnection();
                        lock (qg) q.Clear();
                        clientOn = true;
                        Log.I("主程序接上了安全桌面键鼠通道");
                        while (srv.IsConnected)
                        {
                            byte[] r = null;
                            lock (qg) { if (q.Count == 0) Monitor.Wait(qg, 1000); if (q.Count > 0) r = q.Dequeue(); }
                            if (r == null) { srv.Write(Rec(0, 0, 0, 0, 0, 0, 0, 0, 0), 0, RecSize); srv.Flush(); continue; } // 心跳，顺便发现断开
                            srv.Write(r, 0, RecSize); srv.Flush();
                        }
                    }
                }
                catch (Exception e) { Log.W("安全桌面通道：" + e.Message); }
                clientOn = false; Swallow = false;
                lock (qg) q.Clear();
                Thread.Sleep(300);
            }
        }

        // ================= 主程序这边 =================
        public static volatile bool Connected;

        public static void StartInMain()
        {
            if (!Paths.Elevated) return;
            Thread t = new Thread(Reader); t.IsBackground = true; t.Name = "secure-reader"; t.Start();
        }

        static void Reader()
        {
            while (true)
            {
                NamedPipeClientStream p = new NamedPipeClientStream(".", PipeName, PipeDirection.In);
                try
                {
                    p.Connect(1000);
                    uint pid; string img;
                    if (!Inject.OwnerOk(p, out pid, out img)) { Log.W("安全桌面通道的主人不对（" + img + "），不用它"); p.Dispose(); Thread.Sleep(5000); continue; }
                    Connected = true;
                    Log.I("已接上安全桌面键鼠通道（PID " + pid + "）");
                    byte[] r = new byte[RecSize];
                    while (true)
                    {
                        int o = 0;
                        while (o < RecSize) { int n = p.Read(r, o, RecSize - o); if (n <= 0) throw new IOException("断开"); o += n; }
                        int a = (int)Bytes.U32(r, 1), b = (int)Bytes.U32(r, 5), c = (int)Bytes.U32(r, 9), d = (int)Bytes.U32(r, 13), e = (int)Bytes.U32(r, 17), f = (int)Bytes.U32(r, 21), g = (int)Bytes.U32(r, 25);
                        if (r[0] == 1)
                        {
                            MSLLHOOKSTRUCT m = new MSLLHOOKSTRUCT(); m.pt.X = b; m.pt.Y = c; m.mouseData = unchecked((uint)d); m.flags = unchecked((uint)e);
                            POINT cur = new POINT(); cur.X = f; cur.Y = g;
                            // 小助手那边的坐标系可能和主程序不一样（缩放）：按虚拟屏幕宽高换算
                            int hv = (int)Bytes.U32(r, 29), iw = (hv >> 16) & 0xFFFF, ih = hv & 0xFFFF;
                            int mw = Native.GetSystemMetrics(Native.SM_CXVIRTUALSCREEN), mh = Native.GetSystemMetrics(Native.SM_CYVIRTUALSCREEN);
                            if (iw > 0 && ih > 0 && (iw != mw || ih != mh))
                            {
                                m.pt.X = (int)Math.Round(m.pt.X * (double)mw / iw); m.pt.Y = (int)Math.Round(m.pt.Y * (double)mh / ih);
                                cur.X = (int)Math.Round(cur.X * (double)mw / iw); cur.Y = (int)Math.Round(cur.Y * (double)mh / ih);
                            }
                            Controller.OnSecureMouse(a, m, cur, iw + "x" + ih + "→" + mw + "x" + mh);
                        }
                        else if (r[0] == 2) Controller.OnSecureKey(unchecked((uint)a), unchecked((uint)b), unchecked((uint)c));
                    }
                }
                catch (Exception) { }
                finally { if (Connected) Log.I("安全桌面键鼠通道断了"); Connected = false; try { p.Dispose(); } catch { } }
                Thread.Sleep(3000);
            }
        }
    }
}
