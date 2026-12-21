// 注入：优先走 SYSTEM 小助手（能进锁屏/UAC/管理员窗口），不在就本进程 SendInput
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Threading;

namespace DuoInput
{
    public static class Inject
    {
        public const string PipeName = "DuoInput-inject";
        static NamedPipeClientStream pipe; static readonly object gate = new object();
        public static long Count;            // 注入事件计数（调试口用）
        public static volatile bool ViaHelper;

        static readonly int InputSize = Marshal.SizeOf(typeof(INPUT));

        public static INPUT Mouse(int dx, int dy, uint data, uint flags)
        {
            INPUT i = new INPUT(); i.type = Native.INPUT_MOUSE;
            i.u.mi.dx = dx; i.u.mi.dy = dy; i.u.mi.mouseData = data; i.u.mi.dwFlags = flags; i.u.mi.dwExtraInfo = Native.MAGIC;
            return i;
        }

        public static INPUT Key(ushort vk, ushort scan, uint flags)
        {
            INPUT i = new INPUT(); i.type = Native.INPUT_KEYBOARD;
            i.u.ki.wVk = vk; i.u.ki.wScan = scan; i.u.ki.dwFlags = flags; i.u.ki.dwExtraInfo = Native.MAGIC;
            return i;
        }

        /// 屏幕坐标 → 绝对注入（覆盖整个虚拟桌面）
        public static INPUT MoveAbs(int x, int y)
        {
            int vl = Native.GetSystemMetrics(Native.SM_XVIRTUALSCREEN), vt = Native.GetSystemMetrics(Native.SM_YVIRTUALSCREEN);
            int vw = Math.Max(2, Native.GetSystemMetrics(Native.SM_CXVIRTUALSCREEN)), vh = Math.Max(2, Native.GetSystemMetrics(Native.SM_CYVIRTUALSCREEN));
            // 像素中心换算到 0..65535，避免整数截断偏 1px
            int nx = (int)((x - vl + 0.5) * 65536.0 / vw), ny = (int)((y - vt + 0.5) * 65536.0 / vh);
            return Mouse(nx, ny, 0, Native.MOUSEEVENTF_MOVE | Native.MOUSEEVENTF_ABSOLUTE | Native.MOUSEEVENTF_VIRTUALDESK);
        }

        /// HID usage → 键盘 INPUT；不认识返回 false
        public static bool KeyInput(uint usage, bool up, out INPUT inp)
        {
            int code; bool isVk; inp = new INPUT();
            if (!KeyMap.ToInject(usage, out code, out isVk)) return false;
            if (isVk) { inp = Key((ushort)code, 0, up ? Native.KEYEVENTF_KEYUP : 0); return true; }
            uint f = Native.KEYEVENTF_SCANCODE | (up ? Native.KEYEVENTF_KEYUP : 0) | ((code & 0xE000) != 0 ? Native.KEYEVENTF_EXTENDEDKEY : 0);
            inp = Key(0, (ushort)(code & 0xFF), f);
            return true;
        }

        public static void Send(params INPUT[] inputs)
        {
            if (inputs.Length == 0) return;
            Interlocked.Add(ref Count, inputs.Length);
            if (TrySendViaHelper(inputs)) return;
            Native.SendInput((uint)inputs.Length, inputs, InputSize);
        }

        public static void Send(List<INPUT> l) { Send(l.ToArray()); }

        /// 只在本进程注入（释放/补按本机自己的键用）
        public static void SendLocal(INPUT[] inputs) { if (inputs.Length > 0) Native.SendInput((uint)inputs.Length, inputs, InputSize); }

        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetNamedPipeServerProcessId(IntPtr pipe, out uint pid);
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool QueryFullProcessImageName(IntPtr h, int flags, System.Text.StringBuilder buf, ref int size);

        static Thread prober;

        /// 管道对面是不是「安装目录里的 DuoInput.exe」
        public static bool OwnerOk(PipeStream p, out uint pid, out string img)
        {
            img = "";
            if (GetNamedPipeServerProcessId(p.SafePipeHandle.DangerousGetHandle(), out pid))
            {
                IntPtr h = OpenProcess(0x1000, false, pid);
                if (h != IntPtr.Zero) { var sb = new System.Text.StringBuilder(1024); int n = sb.Capacity; if (QueryFullProcessImageName(h, 0, sb, ref n)) img = sb.ToString(); Native.CloseHandle(h); }
                else img = "PID " + pid + " 打不开：" + Marshal.GetLastWin32Error();
            }
            else img = "拿不到对面进程号：" + Marshal.GetLastWin32Error();
            return string.Equals(img, SystemHelper.InstalledExe, StringComparison.OrdinalIgnoreCase);
        }

        /// 安装版一启动就去找小助手（以前要等第一次被控才找）
        public static void StartProbe()
        {
            if (!Paths.Elevated) return;
            lock (gate) if (prober == null) { prober = new Thread(Probe); prober.IsBackground = true; prober.Name = "inject-probe"; prober.Start(); }
        }

        /// 控制记录（type=7）：告诉小助手现在要不要吞掉安全桌面上的键鼠，顺便把光标放到 (x,y)
        public const uint TYPE_CONTROL = 7;

        // 钩子回调里不写管道（怕卡住被系统摘钩子）：排进一个单线程队列，保证先后顺序
        static readonly System.Collections.Concurrent.BlockingCollection<int[]> ctlQ = new System.Collections.Concurrent.BlockingCollection<int[]>();
        static Thread ctlThread;
        public static void ControlAsync(bool swallow, int x, int y)
        {
            if (!Paths.Elevated) return;
            if (ctlThread == null) lock (gate) if (ctlThread == null)
                {
                    ctlThread = new Thread(delegate () { foreach (int[] c in ctlQ.GetConsumingEnumerable()) Control(c[0] != 0, c[1], c[2]); });
                    ctlThread.IsBackground = true; ctlThread.Name = "inject-control"; ctlThread.Start();
                }
            ctlQ.Add(new int[] { swallow ? 1 : 0, x, y });
        }

        public static void Control(bool swallow, int x, int y)
        {
            INPUT i = new INPUT(); i.type = TYPE_CONTROL;
            i.u.mi.dx = x; i.u.mi.dy = y; i.u.mi.mouseData = swallow ? 1u : 0u; i.u.mi.dwFlags = 1;
            lock (gate)
            {
                if (pipe == null) return;
                try { byte[] buf = Encode(new INPUT[] { i }); pipe.Write(buf, 0, buf.Length); pipe.Flush(); }
                catch (Exception e) { Log.W("注入小助手断了：" + e.Message); try { pipe.Dispose(); } catch { } pipe = null; ViaHelper = false; }
            }
        }

        /// 后台每 5 秒找一次注入小助手；只认「安装目录里的 DuoInput.exe」开的管道，防止别的程序抢注同名管道偷听按键
        static void Probe()
        {
            while (true)
            {
                if (pipe == null && Paths.Elevated)
                {
                    NamedPipeClientStream p = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
                    try
                    {
                        p.Connect(200);
                        uint pid; string img;
                        if (OwnerOk(p, out pid, out img))
                        {
                            lock (gate) { pipe = p; ViaHelper = true; }
                            Log.I("已接上 SYSTEM 注入小助手（PID " + pid + "）");
                        }
                        else { Log.W("注入管道的主人不对（" + img + "），不用它"); p.Dispose(); }
                    }
                    catch { p.Dispose(); }
                }
                Thread.Sleep(5000);
            }
        }

        static bool TrySendViaHelper(INPUT[] inputs)
        {
            if (prober == null) lock (gate) if (prober == null) { prober = new Thread(Probe); prober.IsBackground = true; prober.Name = "inject-probe"; prober.Start(); }
            lock (gate)
            {
                if (pipe == null) return false;
                try
                {
                    byte[] buf = Encode(inputs);
                    pipe.Write(buf, 0, buf.Length); pipe.Flush();
                    return true;
                }
                catch (Exception e)
                {
                    Log.W("注入小助手断了，改本进程注入：" + e.Message);
                    try { pipe.Dispose(); } catch { }
                    pipe = null; ViaHelper = false; return false;
                }
            }
        }

        // 管道格式：u16 count，每条 17 字节：u8 type, i32 a, i32 b, u32 c, u32 d
        //  鼠标：a=dx b=dy c=mouseData d=flags；键盘：a=vk b=scan c=flags d=0
        static byte[] Encode(INPUT[] inputs)
        {
            byte[] b = new byte[2 + inputs.Length * 17]; b[0] = (byte)(inputs.Length >> 8); b[1] = (byte)inputs.Length; int o = 2;
            foreach (INPUT i in inputs)
            {
                b[o] = (byte)i.type;
                if (i.type == Native.INPUT_MOUSE || i.type == TYPE_CONTROL)
                {
                    Bytes.PutU32(b, o + 1, unchecked((uint)i.u.mi.dx)); Bytes.PutU32(b, o + 5, unchecked((uint)i.u.mi.dy));
                    Bytes.PutU32(b, o + 9, i.u.mi.mouseData); Bytes.PutU32(b, o + 13, i.u.mi.dwFlags);
                }
                else
                {
                    Bytes.PutU32(b, o + 1, i.u.ki.wVk); Bytes.PutU32(b, o + 5, i.u.ki.wScan); Bytes.PutU32(b, o + 9, i.u.ki.dwFlags);
                }
                o += 17;
            }
            return b;
        }

        public static INPUT[] Decode(Stream s)
        {
            byte[] h = ReadExact(s, 2); if (h == null) return null;
            int n = (h[0] << 8) | h[1];
            byte[] b = ReadExact(s, n * 17); if (b == null) return null;
            INPUT[] r = new INPUT[n];
            for (int k = 0; k < n; k++)
            {
                int o = k * 17;
                if (b[o] == TYPE_CONTROL)
                {
                    INPUT c = new INPUT(); c.type = TYPE_CONTROL;
                    c.u.mi.dx = unchecked((int)Bytes.U32(b, o + 1)); c.u.mi.dy = unchecked((int)Bytes.U32(b, o + 5)); c.u.mi.mouseData = Bytes.U32(b, o + 9); c.u.mi.dwFlags = Bytes.U32(b, o + 13);
                    r[k] = c;
                }
                else if (b[o] == Native.INPUT_MOUSE)
                    r[k] = Mouse(unchecked((int)Bytes.U32(b, o + 1)), unchecked((int)Bytes.U32(b, o + 5)), Bytes.U32(b, o + 9), Bytes.U32(b, o + 13));
                else
                    r[k] = Key((ushort)Bytes.U32(b, o + 1), (ushort)Bytes.U32(b, o + 5), Bytes.U32(b, o + 9));
            }
            return r;
        }

        static byte[] ReadExact(Stream s, int n)
        {
            byte[] b = new byte[n]; int o = 0;
            while (o < n) { int r = s.Read(b, o, n - o); if (r <= 0) return null; o += r; }
            return b;
        }
    }
}
