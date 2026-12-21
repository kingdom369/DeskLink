// 和 Mac 的会话：连接策略（局域网优先、Tailscale 兜底）、配对、心跳、消息分发、发送队列
using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace DuoInput
{
    public enum Mode { Local, Remote, Controlled }

    /// 发送队列：鼠标位移合并，其他消息保序
    public sealed class Outbox
    {
        readonly object g = new object(); readonly AutoResetEvent ev = new AutoResetEvent(false);
        float mdx, mdy; bool hasMove;
        List<KeyValuePair<byte, byte[]>> q = new List<KeyValuePair<byte, byte[]>>();
        public Connection Conn;

        public Outbox() { Thread t = new Thread(Loop); t.IsBackground = true; t.Name = "outbox"; t.Priority = ThreadPriority.AboveNormal; t.Start(); }

        public void Move(float dx, float dy) { Peer.LastInputTick = Environment.TickCount; lock (g) { mdx += dx; mdy += dy; hasMove = true; } ev.Set(); }

        public void Add(byte type, byte[] body)
        {
            if (type == Msg.KEY || type == Msg.BUTTON || type == Msg.WHEEL) Peer.LastInputTick = Environment.TickCount;
            lock (g) { FlushMove(); q.Add(new KeyValuePair<byte, byte[]>(type, body)); }
            ev.Set();
        }

        void FlushMove() { if (hasMove) { q.Add(new KeyValuePair<byte, byte[]>(Msg.MOVE, new W().F32(mdx).F32(mdy).Done())); mdx = mdy = 0; hasMove = false; } }

        int gen;   // 换连接时 +1，旧连接留下的消息不会发到新连接上

        public void Clear() { lock (g) { q.Clear(); hasMove = false; mdx = mdy = 0; gen++; } }

        public void Attach(Connection c) { lock (g) { q.Clear(); hasMove = false; mdx = mdy = 0; gen++; Conn = c; } }

        void Loop()
        {
            while (true)
            {
                ev.WaitOne(200);
                List<KeyValuePair<byte, byte[]>> batch; Connection c; int myGen;
                lock (g) { FlushMove(); if (q.Count == 0) continue; batch = q; q = new List<KeyValuePair<byte, byte[]>>(); c = Conn; myGen = gen; }
                if (c == null || c.Closed || !Peer.Ready) continue;
                lock (g) { if (myGen != gen || c != Conn) continue; }
                c.SendBatch(batch);
            }
        }
    }

    public static class Peer
    {
        public static Identity Me;
        public static readonly Outbox Out = new Outbox();
        public static volatile Connection Main, FileConn;
        public static volatile bool Ready;           // main 通道两边都 READY
        public static volatile int RttMs = -1;
        public static string PeerName = "", PeerOs = "mac";
        public static Action StatusChanged;          // 托盘刷新
        public static Func<Connection, bool> AskPair; // 弹配对码让用户确认；连接断了弹窗自己关（返回 false）

        static bool sentReady, gotReady, pairMine, pairPeer, myTrust, pairingStarted; static int peerStatus;
        static readonly object gate = new object();
        static Thread connector;
        static volatile bool running = true;
        static int backoff = 500;
        static int lastLanProbe = Environment.TickCount;

        public static volatile int LastInputTick;   // 最近一次跨屏键鼠输入（发出或收到）的时刻，文件传输据此让路
        public static volatile Mode Mode = Mode.Local;       // 由 Controller / Receiver 改

        public static void Start()
        {
            connector = new Thread(ConnectLoop); connector.IsBackground = true; connector.Name = "connector"; connector.Start();
            Thread hb = new Thread(HeartbeatLoop); hb.IsBackground = true; hb.Name = "heartbeat"; hb.Start();
        }

        public static void Stop() { running = false; Connection c = Main; if (c != null) c.Close("退出"); c = FileConn; if (c != null) c.Close("退出"); }

        static void Changed() { Action a = StatusChanged; if (a != null) try { a(); } catch { } }

        public static bool IsLan(string addr)
        {
            IPAddress ip; if (!IPAddress.TryParse(addr, out ip)) return false;
            byte[] b = ip.GetAddressBytes(); if (b.Length != 4) return false;
            return b[0] == 10 || (b[0] == 192 && b[1] == 168) || (b[0] == 172 && b[1] >= 16 && b[1] < 32);
        }

        // ---------------- 连接 ----------------
        static void ConnectLoop()
        {
            while (running)
            {
                Connection m = Main;
                if (m == null || m.Closed)
                {
                    Connection c = Race();
                    if (c != null) { backoff = 500; Adopt(c); }
                    else { Thread.Sleep(backoff); backoff = Math.Min(5000, backoff * 2); }
                }
                else
                {
                    // 走的是 Tailscale：每 60 秒试一次局域网，不在远控/被控时才切
                    if (Ready && !IsLan(m.RemoteAddr) && Mode == Mode.Local && unchecked(Environment.TickCount - lastLanProbe) > 60000)
                    {
                        lastLanProbe = Environment.TickCount;
                        foreach (string a in Settings.Current.peerAddrs)
                        {
                            if (!IsLan(a)) continue;
                            try
                            {
                                Connection c = Connection.Open(a, Settings.Current.port, "main", Me, 800, CancellationToken.None);
                                if (Trust.Has(c.PeerIdB64)) { Log.I("局域网恢复，切回 " + a); m.Close("切到局域网"); Adopt(c); break; }
                                c.Close("不是信任的设备");
                            }
                            catch { }
                        }
                    }
                    if (Ready && (FileConn == null || FileConn.Closed)) OpenFileChannel(m.RemoteAddr);
                    Thread.Sleep(500);
                }
            }
        }

        /// 局域网地址先连，300ms 后其他地址并行，谁先握手成功用谁
        static Connection Race()
        {
            List<string> addrs = new List<string>(Settings.Current.peerAddrs);
            if (addrs.Count == 0) return null;
            List<string> lan = addrs.FindAll(IsLan), other = addrs.FindAll(delegate (string a) { return !IsLan(a); });
            object g = new object(); Connection won = null; int pending = 0; bool abandoned = false;
            CancellationTokenSource cts = new CancellationTokenSource();
            Action<string> attempt = delegate (string addr)
            {
                lock (g) pending++;
                ThreadPool.QueueUserWorkItem(delegate
                {
                    Connection c = null;
                    try { c = Connection.Open(addr, Settings.Current.port, "main", Me, 2500, cts.Token); } catch (Exception e) { Log.I("连 " + addr + " 失败：" + e.Message); }
                    lock (g)
                    {
                        if (c != null) { if (won == null && !abandoned) won = c; else c.Close("别的地址先连上了/这一轮已放弃"); }
                        pending--; Monitor.PulseAll(g);
                    }
                });
            };
            // 等到有人赢、或者这一轮全部失败、或者超时
            Action<int> wait = delegate (int ms)
            {
                int deadline = Environment.TickCount + ms;
                lock (g) while (won == null && pending > 0) { int left = deadline - Environment.TickCount; if (left <= 0) break; Monitor.Wait(g, left); }
            };
            foreach (string a in lan) attempt(a);
            if (lan.Count > 0) wait(300);
            lock (g) { if (won != null) { cts.Cancel(); return won; } }
            foreach (string a in other) attempt(a);
            wait(6000);
            cts.Cancel();
            lock (g) { abandoned = true; return won; }
        }

        static void Adopt(Connection c)
        {
            lock (gate) { sentReady = gotReady = pairMine = pairPeer = pairingStarted = false; peerStatus = 0; Ready = false; myTrust = Trust.Has(c.PeerIdB64); }
            Main = c; PeerName = c.PeerName; PeerOs = c.PeerOs;
            Out.Attach(c);
            c.OnMessage = OnMain; c.OnClosed = delegate (string why) { OnMainClosed(c, why); };
            c.StartReceive();
            Log.I("已连上 " + c.PeerName + "（" + c.RemoteAddr + "）" + (myTrust ? "，已信任" : "，没配对过"));
            c.Send(Msg.PAIR, new byte[] { (byte)(myTrust ? 2 : 3) });   // 协议 4.2：先报自己的信任状态
            Changed();
        }

        /// 收到对方信任状态后决定：两边都信任 → READY；否则两边都弹配对码
        static void OnPeerStatus(Connection c, int status)
        {
            bool both;
            lock (gate) { peerStatus = status; both = myTrust && status == 2; }
            if (both) SendReady(); else StartPairing(c);
        }

        static void StartPairing(Connection c)
        {
            lock (gate) { if (pairingStarted) return; pairingStarted = true; }
            Log.I("需要配对，配对码 " + c.PairCode);
            Changed();
            ThreadPool.QueueUserWorkItem(delegate
            {
                bool ok = AskPair != null && AskPair(c);
                if (c.Closed) return;
                c.Send(Msg.PAIR, new byte[] { (byte)(ok ? 1 : 0) });
                if (!ok) { c.Close("用户说配对码不一致"); return; }
                lock (gate) pairMine = true;
                FinishPairIfBoth(c);
            });
            Timer t = null;
            t = new Timer(delegate { if (!Ready && !c.Closed && Main == c) c.Close("配对超时"); t.Dispose(); }, null, 120000, Timeout.Infinite);
        }

        static void FinishPairIfBoth(Connection c)
        {
            lock (gate) { if (!(pairMine && pairPeer)) return; }
            Trust.Add(c.PeerIdB64, c.PeerName, c.PeerOs);
            Log.I("配对完成：" + c.PeerName);
            SendReady();
        }

        static void SendReady()
        {
            Connection c = Main; if (c == null) return;
            c.Send(Msg.READY, null);
            lock (gate) { sentReady = true; if (gotReady) BecomeReady(); }
        }

        static void BecomeReady()
        {
            Ready = true;
            Log.I("通道就绪");
            SendConfig();
            Changed();
        }

        static void OnMainClosed(Connection c, string why)
        {
            if (Main != c) return;
            Ready = false; RttMs = -1;
            Controller.OnDisconnected();
            Receiver.OnDisconnected();
            Connection f = FileConn; if (f != null) f.Close("主通道断了");
            Changed();
        }

        // ---------------- file 通道 ----------------
        static void OpenFileChannel(string addr)
        {
            try
            {
                Connection f = Connection.Open(addr, Settings.Current.port, "file", Me, 2500, CancellationToken.None);
                if (!Trust.Has(f.PeerIdB64)) { f.Close("不信任"); return; }
                f.SetSendBuffer(32 * 1024);
                f.OnMessage = delegate (byte t, byte[] b)
                {
                    if (t == Msg.PAIR) { if (b.Length == 0 || b[0] != 2) f.Close("文件通道对方不信任本机"); return; }
                    if (t == Msg.READY || t == Msg.PING || t == Msg.PONG) return;
                    Files.OnMessage(f, t, b);
                };
                f.OnClosed = delegate (string why) { Files.OnChannelClosed(f); };
                FileConn = f;
                f.StartReceive();
                f.Send(Msg.PAIR, new byte[] { 2 });
                f.Send(Msg.READY, null);
                Files.OnChannelOpen(f);
                Log.I("文件通道已开");
            }
            catch (Exception e) { Log.W("开文件通道失败：" + e.Message); Thread.Sleep(2000); }
        }

        // ---------------- 心跳 ----------------
        static void HeartbeatLoop()
        {
            while (true)
            {
                Thread.Sleep(500);
                Connection c = Main;
                if (c == null || c.Closed) continue;
                if (Environment.TickCount - c.LastRecvTick > 1500 && Ready) { Log.W("心跳超时，断开"); c.Close("心跳超时"); continue; }
                if (!Ready && Environment.TickCount - c.LastRecvTick > 130000) { c.Close("握手后一直没响应"); continue; }
                ulong now = (ulong)DateTime.UtcNow.Ticks / 10000;
                c.Send(Msg.PING, new W().U64(now).Done());
                if (Mode == Mode.Remote) Out.Add(Msg.KEYSYNC, Controller.KeySyncBody());
                Connection f = FileConn;
                if (f != null && !f.Closed) f.Send(Msg.PING, new W().U64(now).Done());
            }
        }

        // ---------------- 消息分发 ----------------
        static void OnMain(byte t, byte[] b)
        {
            try
            {
                switch (t)
                {
                    case Msg.PING: Main.Send(Msg.PONG, b); return;
                    case Msg.PONG:
                        {
                            ulong sent = new R(b).U64(); ulong now = (ulong)DateTime.UtcNow.Ticks / 10000;
                            int rtt = (int)(now - sent); if (rtt >= 0 && rtt < 60000) { RttMs = rtt; Changed(); }
                            return;
                        }
                    case Msg.PAIR:
                        {
                            int v = b.Length > 0 ? b[0] : 0;
                            if (v == 2 || v == 3) OnPeerStatus(Main, v);
                            else if (v == 1) { lock (gate) pairPeer = true; FinishPairIfBoth(Main); }
                            else Main.Close("对方说配对码不一致");
                            return;
                        }
                    case Msg.READY:
                        lock (gate) { gotReady = true; if (sentReady && !Ready) BecomeReady(); }
                        return;
                }
                if (!Ready) return;
                R r = new R(b);
                switch (t)
                {
                    case Msg.CONFIG: OnConfig(Encoding.UTF8.GetString(b)); break;
                    case Msg.ENTER: { float pos = r.F32(); uint mods = r.U32(); Receiver.OnEnter(pos, mods); break; }
                    case Msg.LEAVE: Receiver.OnLeave(); break;
                    case Msg.RETURN: Controller.OnReturn(r.F32()); break;
                    case Msg.TAKEOVER: Controller.OnTakeover(); break;
                    case Msg.MOVE: { LastInputTick = Environment.TickCount; float dx = r.F32(), dy = r.F32(); Receiver.OnMove(dx, dy); break; }
                    case Msg.BUTTON: { LastInputTick = Environment.TickCount; byte btn = r.U8(), down = r.U8(); Receiver.OnButton(btn, down != 0); break; }
                    case Msg.WHEEL: { LastInputTick = Environment.TickCount; int dy = r.I32(), dx = r.I32(); byte f = r.U8(); Receiver.OnWheel(dy, dx, f); break; }
                    case Msg.KEY: { LastInputTick = Environment.TickCount; uint u = r.U32(); byte down = r.U8(); byte rep = r.Left > 0 ? r.U8() : (byte)0; Receiver.OnKey(u, down != 0, rep != 0); break; }
                    case Msg.KEYSYNC: { int n = r.U8(); List<uint> l = new List<uint>(); for (int i = 0; i < n; i++) l.Add(r.U32()); Receiver.OnKeySync(l); break; }
                    case Msg.CLIP: Clip.OnOffer(Encoding.UTF8.GetString(b)); break;
                    case Msg.LOCK: Log.I("对方要求锁屏"); Native.LockWorkStation(); break;
                    case Msg.NOTICE: Tray.Notify(Encoding.UTF8.GetString(b)); break;
                }
            }
            catch (Exception e) { Log.E("处理消息 0x" + t.ToString("x2") + " 出错：" + e); }
        }

        // ---------------- CONFIG ----------------
        public static void SendConfig()
        {
            Settings s = Settings.Current;
            var d = new Dictionary<string, object>();
            d["rev"] = s.layoutRev; d["peerSide"] = s.peerSide; d["swapCtrlCmd"] = s.swapCtrlCmd; d["name"] = Environment.MachineName;
            d["addrs"] = new string[0];
            Connection c = Main; if (c != null && Ready) c.Send(Msg.CONFIG, Encoding.UTF8.GetBytes(new JavaScriptSerializer().Serialize(d)));
        }

        static void OnConfig(string json)
        {
            var d = (Dictionary<string, object>)new JavaScriptSerializer().DeserializeObject(json);
            Settings s = Settings.Current; bool save = false;
            long rev = d.ContainsKey("rev") ? Convert.ToInt64(d["rev"]) : 0;
            if (rev > s.layoutRev)
            {
                if (d.ContainsKey("peerSide")) s.peerSide = Screens.SideName(Screens.Opposite(Screens.ParseSide((string)d["peerSide"])));
                if (d.ContainsKey("swapCtrlCmd")) s.swapCtrlCmd = (bool)d["swapCtrlCmd"];
                s.layoutRev = rev; save = true;
                Log.I("按对方设置更新：Mac 在我的 " + s.peerSide + "，交换 Ctrl/⌘=" + s.swapCtrlCmd);
            }
            if (d.ContainsKey("addrs") && d["addrs"] is object[])
            {
                List<string> lan = new List<string>();
                foreach (object o in (object[])d["addrs"]) { string a = o as string; if (a != null && IsLan(a)) lan.Add(a); }
                if (lan.Count > 0)
                {
                    List<string> merged = new List<string>(lan);
                    foreach (string a in s.peerAddrs) if (!IsLan(a) && !merged.Contains(a)) merged.Add(a);
                    if (string.Join(",", merged) != string.Join(",", s.peerAddrs)) { s.peerAddrs = merged; save = true; Log.I("记住 Mac 地址：" + string.Join(", ", merged)); }
                }
            }
            if (save) { s.Save(); Changed(); }
        }
    }
}
