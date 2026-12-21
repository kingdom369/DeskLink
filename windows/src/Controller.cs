// 控制方：低级钩子线程。本地模式看边缘穿越；远控模式吞掉本机键鼠转发给 Mac；被控模式看有没有人摸真实键鼠
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace DuoInput
{
    public static class Controller
    {
        static LowLevelProc mouseProc = MouseHook, keyProc = KeyHook; // 静态字段持有，防止被 GC
        static IntPtr hMouse, hKey;
        static uint hookThreadId;
        static volatile int lastHookTick;
        static int lastReinstall = Environment.TickCount - 120000;
        static Screens sc;
        static readonly object g = new object();

        // 本地物理按着的键（HID），和远控期间按着的键
        static readonly HashSet<uint> down = new HashSet<uint>();
        static readonly HashSet<uint> remoteHeld = new HashSet<uint>();
        static bool leftDown, anyButtonDown;
        static POINT center; static double centerScale = 1;
        static float lastPos = 0.5f;
        static int rawDx, rawDy, rawTick;
        static double takeoverDist; static POINT lastPhys; static bool havePhys;
        public static volatile bool AllowInjectedCross;   // 调试：允许注入的移动触发穿越
        static bool stripShown;

        public static void Start()
        {
            RestoreCursors();
            sc = Screens.Load();
            Thread t = new Thread(HookThread); t.IsBackground = true; t.Name = "hooks"; t.Priority = ThreadPriority.Highest;
            t.SetApartmentState(ApartmentState.STA); t.Start();
            Thread w = new Thread(Watchdog); w.IsBackground = true; w.Name = "hook-watchdog"; w.Start();
        }

        sealed class RawWindow : NativeWindow
        {
            public RawWindow()
            {
                CreateParams cp = new CreateParams(); cp.Parent = Native.HWND_MESSAGE; CreateHandle(cp);
                RAWINPUTDEVICE[] d = new RAWINPUTDEVICE[1];
                d[0].usUsagePage = 1; d[0].usUsage = 2; d[0].dwFlags = Native.RIDEV_INPUTSINK; d[0].hwndTarget = Handle;
                if (!Native.RegisterRawInputDevices(d, 1, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE)))) Log.W("注册原始输入失败 " + Marshal.GetLastWin32Error());
            }
            protected override void WndProc(ref Message m)
            {
                if (m.Msg == Native.WM_INPUT)
                {
                    uint hs = (uint)Marshal.SizeOf(typeof(RAWINPUTHEADER)), size = 0;
                    Native.GetRawInputData(m.LParam, Native.RID_INPUT, IntPtr.Zero, ref size, hs);
                    if (size > 0 && size < 1024)
                    {
                        IntPtr buf = Marshal.AllocHGlobal((int)size);
                        try
                        {
                            if (Native.GetRawInputData(m.LParam, Native.RID_INPUT, buf, ref size, hs) == size)
                            {
                                RAWINPUTHEADER h = (RAWINPUTHEADER)Marshal.PtrToStructure(buf, typeof(RAWINPUTHEADER));
                                if (h.dwType == Native.RIM_TYPEMOUSE)
                                {
                                    RAWMOUSE r = (RAWMOUSE)Marshal.PtrToStructure(new IntPtr(buf.ToInt64() + hs), typeof(RAWMOUSE));
                                    if ((r.usFlags & 1) == 0 && (r.lLastX != 0 || r.lLastY != 0)) { rawDx = r.lLastX; rawDy = r.lLastY; rawTick = Environment.TickCount; }
                                }
                            }
                        }
                        finally { Marshal.FreeHGlobal(buf); }
                    }
                }
                base.WndProc(ref m);
            }
        }

        static void Install()
        {
            if (hMouse != IntPtr.Zero) Native.UnhookWindowsHookEx(hMouse);
            if (hKey != IntPtr.Zero) Native.UnhookWindowsHookEx(hKey);
            IntPtr mod = Native.GetModuleHandle(null);
            hMouse = Native.SetWindowsHookEx(Native.WH_MOUSE_LL, mouseProc, mod, 0);
            hKey = Native.SetWindowsHookEx(Native.WH_KEYBOARD_LL, keyProc, mod, 0);
            lastHookTick = Environment.TickCount;
            Log.I("钩子已装：mouse=" + hMouse + " key=" + hKey);
        }

        static void HookThread()
        {
            hookThreadId = Native.GetCurrentThreadId();
            RawWindow rw = new RawWindow();
            Install();
            MSG msg;
            while (Native.GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
            {
                if (msg.hwnd == IntPtr.Zero && msg.message == Native.WM_USER + 1) { Log.W("钩子疑似被系统摘掉，重装"); Install(); continue; }
                Native.TranslateMessage(ref msg); Native.DispatchMessage(ref msg);
            }
            GC.KeepAlive(rw);
        }

        static void Watchdog()
        {
            while (true)
            {
                Thread.Sleep(3000);
                try { Screens s = Screens.Load(); lock (g) sc = s; } catch { }
                // 有人在动键鼠（系统记录的最近输入很新），但钩子 3 秒都没被调用 → 钩子被摘了
                // 注意：普通权限运行时，输入给管理员窗口的事件钩子本来就收不到，也会触发这一条；所以最多每 60 秒重装一次
                if (Environment.TickCount - lastHookTick > 3000 && Native.IdleMs() < 1500 && hookThreadId != 0 && unchecked(Environment.TickCount - lastReinstall) > 60000)
                {
                    lastReinstall = Environment.TickCount;
                    Native.PostThreadMessage(hookThreadId, Native.WM_USER + 1, IntPtr.Zero, IntPtr.Zero);
                }
            }
        }

        static bool Mod(uint hidA, uint hidB) { return down.Contains(KeyMap.KB | hidA) || down.Contains(KeyMap.KB | hidB); }
        static bool CtrlAltShift() { if (Peer.Mode != Mode.Remote) CalibrateMods(); return Mod(0xE0, 0xE4) && Mod(0xE2, 0xE6) && Mod(0xE1, 0xE5); }

        // HID 修饰键 → Windows 虚拟键（左右分开）
        static readonly int[] ModVk = { 0xA2, 0xA0, 0xA4, 0x5B, 0xA3, 0xA1, 0xA5, 0x5C };

        /// 本地模式下用系统的真实按键状态校准修饰键记录（锁屏/安全桌面上的抬起钩子收不到，会残留）
        static void CalibrateMods()
        {
            lock (g)
                for (int i = 0; i < 8; i++)
                {
                    uint u = KeyMap.KB | (uint)(0xE0 + i);
                    if (down.Contains(u) && (Native.GetAsyncKeyState(ModVk[i]) & 0x8000) == 0) down.Remove(u);
                }
        }

        /// 锁屏/解锁/会话切换时清空按键记录
        public static void ClearKeys() { lock (g) { down.Clear(); remoteMap.Clear(); } }

        static readonly Dictionary<uint, uint> remoteMap = new Dictionary<uint, uint>(); // 远控时：物理键 → 按下时发出去的键（抬起用同一个）

        static bool CrossModifierOk()
        {
            switch (Settings.Current.crossModifier)
            {
                case "shift": return Mod(0xE1, 0xE5);
                case "ctrl": return Mod(0xE0, 0xE4);
                case "alt": return Mod(0xE2, 0xE6);
                default: return true;
            }
        }

        // ---------------- 鼠标钩子 ----------------
        static IntPtr MouseHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode < 0) return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
            lastHookTick = Environment.TickCount;
            MSLLHOOKSTRUCT m = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));
            int msg = wParam.ToInt32();
            bool ours = m.dwExtraInfo == Native.MAGIC;
            bool injected = (m.flags & Native.LLMHF_INJECTED) != 0;
            try
            {
                if (msg == Native.WM_LBUTTONDOWN) leftDown = true; else if (msg == Native.WM_LBUTTONUP) leftDown = false;
                Mode mode = Peer.Mode;

                if (mode != Mode.Remote) DropStripCheck(msg, m.pt);
                if (ours) return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);

                if (mode == Mode.Remote)
                {
                    HandleRemoteMouse(msg, m);
                    return new IntPtr(1); // 吞掉
                }
                if (mode == Mode.Controlled)
                {
                    if (!injected) PhysicalWhileControlled(msg, m.pt);
                    return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
                }
                // 本地模式。按键状态按事件自己记：钩子被调用时系统的按键状态还没更新，
                // 松开那一下读 GetAsyncKeyState 仍是「按着」，以前就是这样卡死成「一直按着」、推不过边
                int bit = ButtonBit(msg);
                if (bit != 0)
                {
                    if (msg == Native.WM_LBUTTONDOWN || msg == Native.WM_RBUTTONDOWN || msg == Native.WM_MBUTTONDOWN || msg == Native.WM_XBUTTONDOWN) buttons |= bit;
                    else buttons &= ~bit;
                    anyButtonDown = buttons != 0;
                }
                // 移动时按键状态是准的：漏掉的松开（远控中松开、安全桌面上松开）在这里补正
                if (msg == Native.WM_MOUSEMOVE && anyButtonDown && !AnyButtonPhysicallyDown()) { buttons = 0; anyButtonDown = false; }
                if (msg == Native.WM_MOUSEMOVE && (!injected || AllowInjectedCross) && Peer.Ready && !anyButtonDown)
                {
                    if (TryCross(m.pt)) return new IntPtr(1);
                }
            }
            catch (Exception e) { Log.E("鼠标钩子出错：" + e.Message); }
            return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
        }

        // ---------------- 锁屏/UAC 安全桌面上的鼠标（小助手转来的） ----------------
        /// cur = 小助手那边事件发生时的真实光标位置（主程序在安全桌面上读不到光标）
        static int secLogTick = Environment.TickCount - 10000;
        public static void OnSecureMouse(int msg, MSLLHOOKSTRUCT m, POINT cur, string scale)
        {
            bool injected = (m.flags & Native.LLMHF_INJECTED) != 0;
            if (unchecked(Environment.TickCount - secLogTick) > 1000)
            {
                secLogTick = Environment.TickCount;
                Log.I("安全桌面鼠标：msg=" + msg + " pt=" + m.pt.X + "," + m.pt.Y + " cur=" + cur.X + "," + cur.Y + " 比例 " + scale + " mode=" + Peer.Mode + " ready=" + Peer.Ready + " buttons=" + buttons + " injected=" + injected);
            }
            if (injected) return;
            try
            {
                Mode mode = Peer.Mode;
                if (mode == Mode.Remote)
                {
                    // 小助手把光标吞住不动：增量 = pt - 当前光标；换成「以 center 为原点」交给原来的转发逻辑
                    MSLLHOOKSTRUCT m2 = m; m2.pt.X = center.X + (m.pt.X - cur.X); m2.pt.Y = center.Y + (m.pt.Y - cur.Y);
                    HandleRemoteMouse(msg, m2);
                    return;
                }
                if (mode == Mode.Controlled) { PhysicalWhileControlled(msg, m.pt); return; }
                int bit = ButtonBit(msg);
                if (bit != 0)
                {
                    if (msg == Native.WM_LBUTTONDOWN || msg == Native.WM_RBUTTONDOWN || msg == Native.WM_MBUTTONDOWN || msg == Native.WM_XBUTTONDOWN) buttons |= bit;
                    else buttons &= ~bit;
                    anyButtonDown = buttons != 0;
                }
                if (msg == Native.WM_MOUSEMOVE && Peer.Ready && !anyButtonDown) TrySecureCross(m.pt, cur);
            }
            catch (Exception e) { Log.E("安全桌面鼠标出错：" + e.Message); }
        }

        static void TrySecureCross(POINT pt, POINT cur)
        {
            Screens s; lock (g) s = sc;
            Side side = Settings.Current.PeerSide;
            POINT c = s.Clamp(pt.X, pt.Y);
            if (!s.AtOuterEdge(c.X, c.Y, side, 0)) return;
            bool beyond = side == Side.Right ? pt.X > c.X : side == Side.Left ? pt.X < c.X : side == Side.Bottom ? pt.Y > c.Y : pt.Y < c.Y;
            // 安全桌面上拿不到原始增量：光标已经贴边、这次移动被边挡住没动（另一方向也几乎没动）→ 当成往外推
            bool horiz = side == Side.Left || side == Side.Right;
            bool stuck = s.AtOuterEdge(cur.X, cur.Y, side, 0) &&
                (horiz ? pt.X == cur.X && Math.Abs(pt.Y - cur.Y) <= 8 : pt.Y == cur.Y && Math.Abs(pt.X - cur.X) <= 8);
            if (!(beyond || stuck)) return;
            if (Settings.Current.blockCorners && s.InCorner(c.X, c.Y, 24)) return;
            if (!CrossModifierOk()) return;
            Log.I("锁屏/UAC 界面上推出边缘");
            EnterRemote(s.PosOnEdge(c.X, c.Y, side), s);
        }

        static int buttons; // 本地按着的鼠标键位：1 左 2 右 4 中 8 侧键

        static int ButtonBit(int msg)
        {
            switch (msg)
            {
                case Native.WM_LBUTTONDOWN: case Native.WM_LBUTTONUP: return 1;
                case Native.WM_RBUTTONDOWN: case Native.WM_RBUTTONUP: return 2;
                case Native.WM_MBUTTONDOWN: case Native.WM_MBUTTONUP: return 4;
                case Native.WM_XBUTTONDOWN: case Native.WM_XBUTTONUP: return 8;
            }
            return 0;
        }

        static bool AnyButtonPhysicallyDown()
        {
            return (Native.GetAsyncKeyState(0x01) & 0x8000) != 0 || (Native.GetAsyncKeyState(0x02) & 0x8000) != 0 || (Native.GetAsyncKeyState(0x04) & 0x8000) != 0
                || (Native.GetAsyncKeyState(0x05) & 0x8000) != 0 || (Native.GetAsyncKeyState(0x06) & 0x8000) != 0;
        }

        static bool TryCross(POINT pt)
        {
            Screens s; lock (g) s = sc;
            Side side = Settings.Current.PeerSide;
            POINT c = s.Clamp(pt.X, pt.Y);
            if (!s.AtOuterEdge(c.X, c.Y, side, 0)) return false;
            bool beyond = side == Side.Right ? pt.X > c.X : side == Side.Left ? pt.X < c.X : side == Side.Bottom ? pt.Y > c.Y : pt.Y < c.Y;
            bool rawPush = Environment.TickCount - rawTick < 100 &&
                (side == Side.Right ? rawDx > 0 : side == Side.Left ? rawDx < 0 : side == Side.Bottom ? rawDy > 0 : rawDy < 0);
            POINT cur; Native.GetCursorPos(out cur);
            bool alreadyAtEdge = s.AtOuterEdge(cur.X, cur.Y, side, 0);
            if (!(beyond || (rawPush && alreadyAtEdge))) return false;
            if (Settings.Current.blockCorners && s.InCorner(c.X, c.Y, 24)) return false;
            if (!CrossModifierOk()) return false;
            EnterRemote(s.PosOnEdge(c.X, c.Y, side), s);
            return true;
        }

        public static void EnterRemote(float pos, Screens s)
        {
            if (s == null) lock (g) s = sc;
            uint mods = 0; List<uint> toRelease;
            CalibrateMods();
            lock (g)
            {
                if (Peer.Mode != Mode.Local || !Peer.Ready) return;
                Peer.Mode = Mode.Remote;
                lastPos = pos;
                center = s.Center; centerScale = s.Primary.Scale;
                remoteHeld.Clear(); remoteMap.Clear();
                toRelease = new List<uint>(down);
                foreach (uint u in down)
                    if (KeyMap.IsModifier(u)) { uint mu = KeyMap.Swap(u, Settings.Current.swapCtrlCmd); mods |= KeyMap.ModBit(mu); remoteHeld.Add(mu); remoteMap[u] = mu; }
            }
            Native.SetCursorPos(center.X, center.Y);
            Inject.ControlAsync(true, center.X, center.Y); // 锁屏/UAC 时：小助手吞掉安全桌面上的键鼠、把光标放中间
            Peer.Out.Add(Msg.ENTER, new W().F32(pos).U32(mods).Done());
            ThreadPool.QueueUserWorkItem(delegate
            {
                List<INPUT> l = new List<INPUT>();
                // 先按一下没用的 vkE8，免得单独抬起 Alt/Win 时弹出菜单栏或开始菜单
                bool altOrWin = false;
                foreach (uint u in toRelease) { uint b = u & 0xFF; if (b == 0xE2 || b == 0xE6 || b == 0xE3 || b == 0xE7) altOrWin = true; }
                if (altOrWin) { l.Add(Inject.Key(0xE8, 0, 0)); l.Add(Inject.Key(0xE8, 0, Native.KEYEVENTF_KEYUP)); }
                foreach (uint u in toRelease) { INPUT k; if (Inject.KeyInput(u, true, out k)) l.Add(k); }
                if (l.Count > 0) Inject.SendLocal(l.ToArray());
                HideCursors();
            });
            Log.I("进入 Mac（" + pos.ToString("0.00") + "）");
            Tray.Refresh();
        }

        /// 退出远控回到本机。placeAt = 光标放回本机边缘的位置（null = 用进入时的位置）
        static void ExitRemote(float pos, bool sendLeave, string why)
        {
            List<uint> repress = new List<uint>();
            Screens s;
            lock (g)
            {
                if (Peer.Mode != Mode.Remote) return;
                Peer.Mode = Mode.Local;
                s = sc;
                foreach (uint u in down) if (KeyMap.IsModifier(u)) repress.Add(u);
                remoteHeld.Clear(); remoteMap.Clear();
            }
            if (sendLeave) Peer.Out.Add(Msg.LEAVE, null);
            POINT p = s.EntryPoint(Settings.Current.PeerSide, pos, 2);
            Native.SetCursorPos(p.X, p.Y);
            Inject.ControlAsync(false, p.X, p.Y);
            ThreadPool.QueueUserWorkItem(delegate
            {
                RestoreCursors();
                List<INPUT> l = new List<INPUT>();
                foreach (uint u in repress) { INPUT k; if (Inject.KeyInput(u, false, out k)) l.Add(k); }
                if (l.Count > 0) Inject.SendLocal(l.ToArray());
            });
            Log.I("回到笔记本：" + why);
            Clip.OnBecameActive();
            Tray.Refresh();
        }

        public static void OnReturn(float pos) { ExitRemote(pos, false, "光标从 Mac 推回来"); }
        public static void OnTakeover() { ExitRemote(lastPos, false, "Mac 那边有人操作"); }
        public static void OnDisconnected() { ExitRemote(lastPos, false, "连接断了"); }
        public static void ForceLocal(string why) { ExitRemote(lastPos, true, why); }
        public static void Rescue() { ExitRemote(lastPos, true, "救命热键"); }

        public static void ResetTakeover() { takeoverDist = 0; havePhys = false; }

        static void HandleRemoteMouse(int msg, MSLLHOOKSTRUCT m)
        {
            switch (msg)
            {
                case Native.WM_MOUSEMOVE:
                    {
                        int dx = m.pt.X - center.X, dy = m.pt.Y - center.Y;
                        if (dx != 0 || dy != 0) Peer.Out.Move((float)(dx / centerScale), (float)(dy / centerScale));
                        break;
                    }
                case Native.WM_LBUTTONDOWN: Btn(1, true); break;
                case Native.WM_LBUTTONUP: Btn(1, false); break;
                case Native.WM_RBUTTONDOWN: Btn(2, true); break;
                case Native.WM_RBUTTONUP: Btn(2, false); break;
                case Native.WM_MBUTTONDOWN: Btn(3, true); break;
                case Native.WM_MBUTTONUP: Btn(3, false); break;
                case Native.WM_XBUTTONDOWN: Btn((m.mouseData >> 16) == 1 ? 4 : 5, true); break;
                case Native.WM_XBUTTONUP: Btn((m.mouseData >> 16) == 1 ? 4 : 5, false); break;
                case Native.WM_MOUSEWHEEL:
                case Native.WM_MOUSEHWHEEL:
                    {
                        int d = (short)(m.mouseData >> 16);
                        byte flags = (byte)(d % 120 != 0 ? 1 : 0);
                        bool h = msg == Native.WM_MOUSEHWHEEL;
                        Peer.Out.Add(Msg.WHEEL, new W().I32(h ? 0 : d).I32(h ? d : 0).U8(flags).Done());
                        break;
                    }
            }
        }

        static void Btn(int b, bool d) { Peer.Out.Add(Msg.BUTTON, new W().U8(b).U8(d ? 1 : 0).Done()); }

        static void PhysicalWhileControlled(int msg, POINT pt)
        {
            bool trigger = false;
            if (msg == Native.WM_MOUSEMOVE)
            {
                if (havePhys) takeoverDist += Math.Abs(pt.X - lastPhys.X) + Math.Abs(pt.Y - lastPhys.Y);
                lastPhys = pt; havePhys = true;
                if (takeoverDist > 4) trigger = true;
            }
            else trigger = true;
            if (trigger) { takeoverDist = 0; havePhys = false; ThreadPool.QueueUserWorkItem(delegate { Receiver.Takeover(); }); }
        }

        static void DropStripCheck(int msg, POINT pt)
        {
            if (!Peer.Ready) return;
            if (leftDown && msg == Native.WM_MOUSEMOVE && !stripShown)
            {
                Screens s; lock (g) s = sc;
                Side side = Settings.Current.PeerSide;
                POINT c = s.Clamp(pt.X, pt.Y);
                if (s.AtOuterEdge(c.X, c.Y, side, 3)) { stripShown = true; DropStrip.ShowAt(s.At(c.X, c.Y), side); }
            }
            else if (!leftDown && stripShown && msg == Native.WM_LBUTTONUP) { stripShown = false; DropStrip.HideSoon(); }
        }

        // ---------------- 键盘钩子 ----------------
        static IntPtr KeyHook(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode < 0) return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
            lastHookTick = Environment.TickCount;
            KBDLLHOOKSTRUCT k = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(KBDLLHOOKSTRUCT));
            if (k.dwExtraInfo == Native.MAGIC) return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
            if (KeyCore(k.vkCode, k.scanCode, k.flags)) return new IntPtr(1);
            return Native.CallNextHookEx(IntPtr.Zero, nCode, wParam, lParam);
        }

        /// 锁屏/UAC 安全桌面上的按键（小助手转来的）；吞不吞由小助手按 Swallow 决定
        public static void OnSecureKey(uint vk, uint scan, uint flags) { KeyCore(vk, scan, flags); }

        /// 按键处理核心。返回 true = 这个键要吞掉
        static bool KeyCore(uint vkCode, uint scanCode, uint kflags)
        {
            bool injected = (kflags & Native.LLKHF_INJECTED) != 0;
            bool isDown = (kflags & Native.LLKHF_UP) == 0;
            uint usage = KeyMap.FromHook(vkCode, scanCode, (kflags & Native.LLKHF_EXTENDED) != 0);
            try
            {
                Mode mode = Peer.Mode;
                bool repeat = false;
                if (usage != 0 && !injected)
                {
                    lock (g) { if (isDown) repeat = !down.Add(usage); else down.Remove(usage); }
                }
                // 救命热键 Ctrl+Alt+Shift+Esc：远控中立刻回本机
                if (isDown && usage == (KeyMap.KB | 0x29) && CtrlAltShift() && mode == Mode.Remote) { ThreadPool.QueueUserWorkItem(delegate { Rescue(); }); return true; }
                // 切换热键 Ctrl+Alt+Shift+Space
                if (isDown && !repeat && usage == (KeyMap.KB | 0x2C) && CtrlAltShift())
                {
                    if (mode == Mode.Remote) ThreadPool.QueueUserWorkItem(delegate { ExitRemote(lastPos, true, "热键切回"); });
                    else if (mode == Mode.Local && Peer.Ready) ThreadPool.QueueUserWorkItem(delegate { EnterRemote(0.5f, null); });
                    return true;
                }
                if (mode == Mode.Remote)
                {
                    if (usage != 0)
                    {
                        uint mu;
                        lock (g)
                        {
                            if (isDown) { if (!remoteMap.TryGetValue(usage, out mu)) { mu = KeyMap.Swap(usage, Settings.Current.swapCtrlCmd); remoteMap[usage] = mu; } remoteHeld.Add(mu); }
                            else { if (!remoteMap.TryGetValue(usage, out mu)) mu = KeyMap.Swap(usage, Settings.Current.swapCtrlCmd); remoteMap.Remove(usage); remoteHeld.Remove(mu); }
                        }
                        Peer.Out.Add(Msg.KEY, new W().U32(mu).U8(isDown ? 1 : 0).U8(repeat ? 1 : 0).Done());
                    }
                    return true;
                }
                if (mode == Mode.Controlled && !injected) ThreadPool.QueueUserWorkItem(delegate { Receiver.Takeover(); });
            }
            catch (Exception e) { Log.E("键盘钩子出错：" + e.Message); }
            return false;
        }

        public static byte[] KeySyncBody()
        {
            lock (g)
            {
                W w = new W().U8(Math.Min(255, remoteHeld.Count)); int n = 0;
                foreach (uint u in remoteHeld) { if (n++ >= 255) break; w.U32(u); }
                return w.Done();
            }
        }

        // ---------------- 隐藏/恢复系统光标 ----------------
        static readonly uint[] CursorIds = { 32512, 32513, 32514, 32515, 32516, 32642, 32643, 32644, 32645, 32646, 32648, 32649, 32650, 32651 };
        static readonly object cursorGate = new object();
        static bool hidden;

        static void HideCursors()
        {
            lock (cursorGate)
            {
                if (hidden || Peer.Mode != Mode.Remote) return;
                byte[] and = new byte[128], xor = new byte[128];
                for (int i = 0; i < and.Length; i++) and[i] = 0xFF;
                foreach (uint id in CursorIds) Native.SetSystemCursor(Native.CreateCursor(IntPtr.Zero, 0, 0, 32, 32, and, xor), id);
                hidden = true;
            }
        }

        public static void RestoreCursors()
        {
            lock (cursorGate)
            {
                Native.SystemParametersInfo(0x57, 0, IntPtr.Zero, 0); // SPI_SETCURSORS：恢复用户的光标方案
                hidden = false;
            }
        }

        public static string Status() { return "mode=" + Peer.Mode + " buttons=" + buttons + " down=" + down.Count + " remoteHeld=" + remoteHeld.Count + " hookAge=" + (Environment.TickCount - lastHookTick) + "ms"; }
    }
}
