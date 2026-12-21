// 本机调试口 127.0.0.1:24811：一行 JSON 命令，一行 JSON 回复。默认关闭。
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace DuoInput
{
    public static class DebugPort
    {
        static TcpListener l; static Thread t;

        public static void Start()
        {
            if (l != null) return;
            try { l = new TcpListener(IPAddress.Loopback, 24811); l.Start(); }
            catch (Exception e) { Log.W("调试口开不了：" + e.Message); l = null; return; }
            t = new Thread(Loop); t.IsBackground = true; t.Name = "debug"; t.Start();
            Log.I("调试口已开 127.0.0.1:24811");
        }

        public static void Stop() { if (l != null) { try { l.Stop(); } catch { } l = null; Log.I("调试口已关"); } }

        static void Loop()
        {
            while (l != null)
            {
                TcpClient c;
                try { c = l.AcceptTcpClient(); } catch { return; }
                ThreadPool.QueueUserWorkItem(delegate
                {
                    using (c)
                    {
                        try
                        {
                            StreamReader rd = new StreamReader(c.GetStream(), new UTF8Encoding(false));
                            StreamWriter wr = new StreamWriter(c.GetStream(), new UTF8Encoding(false)); wr.AutoFlush = true;
                            string line;
                            while ((line = rd.ReadLine()) != null) wr.WriteLine(Handle(line));
                        }
                        catch { }
                    }
                });
            }
        }

        static string Handle(string line)
        {
            JavaScriptSerializer js = new JavaScriptSerializer();
            var r = new Dictionary<string, object>();
            try
            {
                var q = (Dictionary<string, object>)js.DeserializeObject(line);
                string cmd = (string)q["cmd"];
                switch (cmd)
                {
                    case "status":
                        {
                            Connection m = Peer.Main;
                            r["connected"] = m != null && !m.Closed; r["ready"] = Peer.Ready; r["peer"] = Peer.PeerName; r["addr"] = m != null ? m.RemoteAddr : "";
                            r["rtt"] = Peer.RttMs; r["mode"] = Peer.Mode.ToString(); r["peerSide"] = Settings.Current.peerSide;
                            r["injected"] = Inject.Count; r["viaHelper"] = Inject.ViaHelper; r["controller"] = Controller.Status(); r["receiver"] = Receiver.Status();
                            r["fileChannel"] = Peer.FileConn != null && !Peer.FileConn.Closed; r["clip"] = Clip.LastEvent; r["progress"] = Files.Progress; r["yieldMs"] = Files.YieldMsNow;
                            r["elevated"] = SystemHelper.IsElevated();
                            break;
                        }
                    case "inject-log":
                        {
                            bool on = q.ContainsKey("on") && (bool)q["on"];
                            StreamWriter old = Receiver.InjectLog; Receiver.InjectLog = null; if (old != null) old.Dispose();
                            if (on) { string p = Path.Combine(Paths.LogDir, "inject.log"); Directory.CreateDirectory(Paths.LogDir); Receiver.InjectLog = new StreamWriter(p, false, new UTF8Encoding(false)); r["path"] = p; }   // 只写固定位置
                            r["ok"] = true; break;
                        }
                    case "test-send":
                        {
                            // 不经过钩子，合成一串无害事件发给 Mac：ENTER、来回小位移、F18 按下抬起、LEAVE
                            int n = q.ContainsKey("n") ? Convert.ToInt32(q["n"]) : 100;
                            if (!Peer.Ready || Peer.Mode != Mode.Local) { r["error"] = "没就绪或不在本地模式"; break; }
                            Peer.Out.Add(Msg.ENTER, new W().F32(0.5f).U32(0).Done());
                            int moves = 0, keys = 0;
                            for (int i = 0; i < n; i++)
                            {
                                float d = (i % 2 == 0) ? 1f : -1f;
                                Peer.Out.Add(Msg.MOVE, new W().F32(d).F32(d).Done()); moves++;
                                if (i % 10 == 0)
                                {
                                    Peer.Out.Add(Msg.KEY, new W().U32(KeyMap.KB | 0x6D).U8(1).U8(0).Done());
                                    Peer.Out.Add(Msg.KEY, new W().U32(KeyMap.KB | 0x6D).U8(0).U8(0).Done()); keys += 2;
                                }
                                if (i % 50 == 49) Thread.Sleep(5);
                            }
                            Peer.Out.Add(Msg.LEAVE, null);
                            r["moves"] = moves; r["keys"] = keys; r["ok"] = true; break;
                        }
                    case "cross": Controller.EnterRemote(q.ContainsKey("pos") ? (float)Convert.ToDouble(q["pos"]) : 0.5f, null); r["ok"] = true; break;
                    case "rescue": Controller.Rescue(); r["ok"] = true; break;
                    case "force-crossing": Files.ForceCrossing = q.ContainsKey("on") && (bool)q["on"]; r["ok"] = true; break;
                    case "drop-file-channel": { Connection f = Peer.FileConn; if (f != null) f.Close("调试：模拟断线"); r["ok"] = f != null; break; }
                    case "allow-injected-cross": Controller.AllowInjectedCross = q.ContainsKey("on") && (bool)q["on"]; r["ok"] = true; break;
                    case "clip-status": r["clip"] = Clip.LastEvent; r["progress"] = Files.Progress; break;
                    default: r["error"] = "不认识的命令"; break;
                }
            }
            catch (Exception e) { r["error"] = e.Message; }
            return js.Serialize(r);
        }
    }
}
