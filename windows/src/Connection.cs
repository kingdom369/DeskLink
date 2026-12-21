// 一条加密连接：握手（协议第 1–4 节）+ 加密帧收发
using System;
using System.Collections.Generic;
using System.IO;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace DuoInput
{
    public static class Msg
    {
        public const byte AUTH = 0x01, PAIR = 0x02, READY = 0x03, PING = 0x04, PONG = 0x05, CONFIG = 0x06;
        public const byte ENTER = 0x10, LEAVE = 0x11, RETURN = 0x12, TAKEOVER = 0x13;
        public const byte MOVE = 0x20, BUTTON = 0x21, WHEEL = 0x22, KEY = 0x30, KEYSYNC = 0x31;
        public const byte CLIP = 0x40, LOCK = 0x50, NOTICE = 0x51;
        public const byte FILE_GET = 0x60, FILE_CHUNK = 0x61, FILE_END = 0x62, FILE_ERR = 0x63, FILE_CANCEL = 0x64;
    }

    /// 简单的大端写入器
    public sealed class W
    {
        readonly MemoryStream ms = new MemoryStream();
        public W U8(int v) { ms.WriteByte((byte)v); return this; }
        public W U16(int v) { ms.WriteByte((byte)(v >> 8)); ms.WriteByte((byte)v); return this; }
        public W U32(uint v) { byte[] b = new byte[4]; Bytes.PutU32(b, 0, v); ms.Write(b, 0, 4); return this; }
        public W I32(int v) { return U32(unchecked((uint)v)); }
        public W U64(ulong v) { byte[] b = new byte[8]; Bytes.PutU64(b, 0, v); ms.Write(b, 0, 8); return this; }
        public W F32(float v) { byte[] b = BitConverter.GetBytes(v); if (BitConverter.IsLittleEndian) Array.Reverse(b); ms.Write(b, 0, 4); return this; }
        public W Raw(byte[] b) { ms.Write(b, 0, b.Length); return this; }
        public W Raw(byte[] b, int off, int len) { ms.Write(b, off, len); return this; }
        public W Str8(string s) { byte[] b = Encoding.UTF8.GetBytes(s); U8(b.Length); return Raw(b); }
        public byte[] Done() { return ms.ToArray(); }
    }

    /// 大端读取器
    public sealed class R
    {
        readonly byte[] b; int p;
        public R(byte[] buf) { b = buf; }
        public int Left { get { return b.Length - p; } }
        public byte U8() { return b[p++]; }
        public uint U32() { uint v = Bytes.U32(b, p); p += 4; return v; }
        public int I32() { return unchecked((int)U32()); }
        public ulong U64() { ulong v = Bytes.U64(b, p); p += 8; return v; }
        public float F32() { byte[] t = Bytes.Slice(b, p, 4); p += 4; if (BitConverter.IsLittleEndian) Array.Reverse(t); return BitConverter.ToSingle(t, 0); }
        public string Str8() { int n = U8(); string s = Encoding.UTF8.GetString(b, p, n); p += n; return s; }
        public byte[] Rest() { byte[] r = Bytes.Slice(b, p, b.Length - p); p = b.Length; return r; }
        public byte[] Take(int n) { byte[] r = Bytes.Slice(b, p, n); p += n; return r; }
    }

    public sealed class Connection
    {
        public readonly string Channel;
        public string PeerName = "", PeerOs = "", PeerIdB64 = "", PairCode = "", RemoteAddr = "";
        public byte[] PeerId;
        public Action<byte, byte[]> OnMessage;
        public Action<string> OnClosed;
        public int LastRecvTick;

        readonly TcpClient tcp; readonly NetworkStream ns;
        FrameCipher tx, rx; readonly object sendLock = new object();
        volatile bool closed; int closeOnce;
        Thread rxThread;

        Connection(TcpClient c, string channel) { tcp = c; ns = c.GetStream(); Channel = channel; }

        public bool Closed { get { return closed; } }

        /// file 通道用小发送缓冲，免得系统里排一大堆数据把键鼠的包挤到后面
        public void SetSendBuffer(int bytes) { try { tcp.Client.SendBufferSize = bytes; } catch { } }

        /// 发起连接并完成握手 + AUTH 互验。失败抛异常。
        public static Connection Open(string host, int port, string channel, Identity me, int timeoutMs, CancellationToken ct)
        {
            TcpClient c = new TcpClient();
            c.NoDelay = true;
            IAsyncResult ar = c.BeginConnect(host, port, null, null);
            if (!ar.AsyncWaitHandle.WaitOne(timeoutMs) || ct.IsCancellationRequested) { try { c.Close(); } catch { } throw new IOException("连不上 " + host); }
            try { c.EndConnect(ar); } catch { try { c.Close(); } catch { } throw; }
            c.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
            Connection k = new Connection(c, channel);
            k.RemoteAddr = host;
            try
            {
                c.ReceiveTimeout = timeoutMs * 2; c.SendTimeout = timeoutMs * 2;
                k.HandshakeAsInitiator(me);
                c.ReceiveTimeout = 0; c.SendTimeout = 10000;
                k.LastRecvTick = Environment.TickCount;
                return k;
            }
            catch { k.Close("握手失败"); throw; }
        }

        void HandshakeAsInitiator(Identity me)
        {
            using (System.Security.Cryptography.ECDiffieHellmanCng eph = Crypto.NewEphemeral())
            {
                var hello = new Dictionary<string, object>();
                hello["v"] = 1; hello["os"] = "windows"; hello["name"] = Environment.MachineName;
                hello["id"] = Convert.ToBase64String(me.Pub); hello["eph"] = Convert.ToBase64String(Crypto.EphPub(eph));
                hello["nonce"] = Convert.ToBase64String(Crypto.Random(32)); hello["channel"] = Channel;
                hello["caps"] = new string[] { "clip", "files", "drop", "lock" };
                byte[] helloI = Encoding.UTF8.GetBytes(new JavaScriptSerializer().Serialize(hello));

                WritePlain(Bytes.Concat(Bytes.Ascii("SKM1"), new byte[] { 1 }, Crypto.Sha256(helloI)));
                byte[] r = ReadPlain();
                if (r.Length < 6 || Encoding.ASCII.GetString(r, 0, 4) != "SKM1" || r[4] != 2) throw new IOException("对方不是 DuoInput v1");
                byte[] helloR = Bytes.Slice(r, 5, r.Length - 5);
                WritePlain(Bytes.Concat(Bytes.Ascii("SKM1"), new byte[] { 3 }, helloI));

                var pr = (Dictionary<string, object>)new JavaScriptSerializer().DeserializeObject(Encoding.UTF8.GetString(helloR));
                if (Convert.ToInt32(pr["v"]) != 1) throw new IOException("协议版本不对");
                PeerIdB64 = (string)pr["id"]; PeerId = Convert.FromBase64String(PeerIdB64);
                byte[] peerEph = Convert.FromBase64String((string)pr["eph"]);
                PeerName = pr.ContainsKey("name") ? (string)pr["name"] : ""; PeerOs = pr.ContainsKey("os") ? (string)pr["os"] : "";
                if (PeerId.Length != 64 || peerEph.Length != 64) throw new IOException("公钥长度不对");

                SessionKeys keys = SessionKeys.Derive(helloI, helloR, Crypto.SharedHash(eph, peerEph));
                tx = new FrameCipher(keys.EncI, keys.MacI); rx = new FrameCipher(keys.EncR, keys.MacR);
                PairCode = keys.Code;

                Send(Msg.AUTH, me.Sign(Bytes.Concat(Bytes.Ascii("SharedKM auth"), new byte[] { (byte)'I' }, keys.T)));
                byte[] first = ReadFrame();
                if (first[0] != Msg.AUTH) throw new IOException("对方没先发 AUTH");
                byte[] sig = Bytes.Slice(first, 1, first.Length - 1);
                if (!Crypto.Verify(PeerId, Bytes.Concat(Bytes.Ascii("SharedKM auth"), new byte[] { (byte)'R' }, keys.T), sig)) throw new IOException("对方身份签名不对");
            }
        }

        void WritePlain(byte[] p) { byte[] l = new byte[4]; Bytes.PutU32(l, 0, (uint)p.Length); ns.Write(Bytes.Concat(l, p), 0, p.Length + 4); }

        byte[] ReadExact(int n)
        {
            byte[] b = new byte[n]; int o = 0;
            while (o < n) { int r = ns.Read(b, o, n - o); if (r <= 0) throw new IOException("对方断开"); o += r; }
            return b;
        }

        byte[] ReadPlain() { uint n = Bytes.U32(ReadExact(4), 0); if (n > 65536) throw new IOException("握手帧太大"); return ReadExact((int)n); }

        byte[] ReadFrame()
        {
            uint n = Bytes.U32(ReadExact(4), 0);
            if (n > 8 * 1024 * 1024 + 128) throw new IOException("帧太大");
            return rx.Open(ReadExact((int)n));
        }

        public void Send(byte type, byte[] body)
        {
            byte[] p = new byte[1 + (body == null ? 0 : body.Length)]; p[0] = type; if (body != null) Buffer.BlockCopy(body, 0, p, 1, body.Length);
            lock (sendLock)
            {
                if (closed) return;
                byte[] f = tx.Seal(p);
                try { ns.Write(f, 0, f.Length); } catch (Exception e) { CloseAsync("发送失败：" + e.Message); }
            }
        }

        /// 多条消息合成一次写，减少延迟
        public void SendBatch(List<KeyValuePair<byte, byte[]>> msgs)
        {
            if (msgs.Count == 0) return;
            lock (sendLock)
            {
                if (closed) return;
                MemoryStream ms = new MemoryStream();
                foreach (var m in msgs)
                {
                    byte[] p = new byte[1 + (m.Value == null ? 0 : m.Value.Length)]; p[0] = m.Key; if (m.Value != null) Buffer.BlockCopy(m.Value, 0, p, 1, m.Value.Length);
                    byte[] f = tx.Seal(p); ms.Write(f, 0, f.Length);
                }
                try { ns.Write(ms.GetBuffer(), 0, (int)ms.Length); } catch (Exception e) { CloseAsync("发送失败：" + e.Message); }
            }
        }

        public void StartReceive()
        {
            rxThread = new Thread(delegate ()
            {
                try
                {
                    while (!closed)
                    {
                        byte[] p = ReadFrame();
                        LastRecvTick = Environment.TickCount;
                        byte[] body = Bytes.Slice(p, 1, p.Length - 1);
                        Action<byte, byte[]> h = OnMessage;
                        if (h != null) h(p[0], body);
                    }
                }
                catch (Exception e) { Close(closed ? "已关闭" : "接收结束：" + e.Message); }
            });
            rxThread.IsBackground = true; rxThread.Name = "rx-" + Channel; rxThread.Start();
        }

        void CloseAsync(string why) { ThreadPool.QueueUserWorkItem(delegate { Close(why); }); }

        public void Close(string why)
        {
            if (Interlocked.Exchange(ref closeOnce, 1) != 0) return;
            closed = true;
            try { tcp.Client.Shutdown(SocketShutdown.Both); } catch { }
            try { tcp.Close(); } catch { }
            Log.I("连接关闭[" + Channel + "]：" + why);
            Action<string> h = OnClosed; if (h != null) { try { h(why); } catch (Exception e) { Log.E("OnClosed 出错：" + e); } }
        }
    }
}
