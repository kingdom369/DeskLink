// 文件通道：给对方提供我们剪贴板里的数据；从对方拉数据（分块、.part 续传）
// v1.1：提供方每个请求并发处理、收到 FILE_CANCEL 立刻停；收方按 (id,index) 分发，各拉取任务互不排队；新剪贴板会取消旧的拉取
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace DuoInput
{
    public sealed class OfferItem
    {
        public int i; public string path; public long size; public bool dir;
        [ScriptIgnore] public string full; [ScriptIgnore] public byte[] blob;
    }

    public sealed class Offer
    {
        public string id; public string kind; public string text; public List<OfferItem> items = new List<OfferItem>(); public long total;
    }

    public sealed class PullJob
    {
        public Offer O; public volatile bool Cancelled; public bool IsClipboard;
    }

    public static class Files
    {
        static readonly object g = new object();
        static readonly List<Offer> mine = new List<Offer>();          // 我们发出去的（对方会来拉）
        static readonly ConcurrentDictionary<string, bool> cancelledServe = new ConcurrentDictionary<string, bool>();
        static readonly ConcurrentDictionary<string, BlockingCollection<Tuple<byte, byte[]>>> routes = new ConcurrentDictionary<string, BlockingCollection<Tuple<byte, byte[]>>>();
        static readonly List<PullJob> active = new List<PullJob>();
        static readonly ManualResetEvent channelUp = new ManualResetEvent(false);
        public static volatile string Progress = "";
        const int Chunk = 256 * 1024;

        public static void Start() { }

        public static void Register(Offer o) { lock (g) { mine.Add(o); while (mine.Count > 8) mine.RemoveAt(0); } }

        public static void OnChannelOpen(Connection f) { channelUp.Set(); }

        public static void OnChannelClosed(Connection f)
        {
            channelUp.Reset();
            foreach (var q in routes.Values) q.TryAdd(Tuple.Create((byte)0, (byte[])null));
        }

        public static void OnMessage(Connection f, byte t, byte[] b)
        {
            R r = new R(b);
            if (t == Msg.FILE_GET)
            {
                string id = r.Str8(); int idx = (int)r.U32(); ulong off = r.U64();
                bool dummy; cancelledServe.TryRemove(id, out dummy);
                ThreadPool.QueueUserWorkItem(delegate { Serve(f, id, idx, (long)off); });
            }
            else if (t == Msg.FILE_CANCEL)
            {
                string id = r.Str8(); cancelledServe[id] = true; Log.I("对方不要了，停发 " + id);
            }
            else if (t == Msg.FILE_CHUNK || t == Msg.FILE_END || t == Msg.FILE_ERR)
            {
                string id = r.Str8(); int idx = (int)r.U32();
                BlockingCollection<Tuple<byte, byte[]>> q;
                if (routes.TryGetValue(id + "|" + idx, out q)) q.TryAdd(Tuple.Create(t, b));   // 不认识的直接丢
            }
        }

        // ---------------- 提供 ----------------
        // 让路（12-21 实测改版）：这台笔记本 Wi-Fi 只有约 0.5MB/s，一块 64KB 就要占 100ms 以上，按 RTT 调速不管用。
        // 新规则：正在跨屏、并且最近 1 秒内有键鼠输入 → 文件完全暂停，只用手停下来的空档传；
        // 跨屏时块改 16KB（发送缓冲 32KB），一块最多占几十毫秒。不跨屏时全速。
        public static volatile bool ForceCrossing;   // 调试：当作正在跨屏且手一直在动
        static bool Crossing { get { return ForceCrossing || Peer.Mode != Mode.Local; } }
        static int yieldMs;
        public static int YieldMsNow { get { return yieldMs; } }
        static void YieldToInput(int bytes)
        {
            if (!Crossing) { yieldMs = 0; return; }
            int waited = 0;
            while ((ForceCrossing || unchecked(Environment.TickCount - Peer.LastInputTick) < 1000) && waited < 30000)
            {
                Thread.Sleep(50); waited += 50;
                if (!Crossing) break;
            }
            yieldMs = waited;
        }

        static int ChunkNow { get { return Crossing ? 16 * 1024 : Chunk; } }
        static void Serve(Connection f, string id, int idx, long off)
        {
            byte[] idb = Encoding.UTF8.GetBytes(id);
            try
            {
                OfferItem it = null;
                lock (g) foreach (Offer o in mine) if (o.id == id && idx >= 0 && idx < o.items.Count) it = o.items[idx];
                if (it == null) throw new IOException("找不到这一项（可能已过期）");
                if (it.blob != null)
                {
                    for (long p = off; p < it.blob.Length; )
                    {
                        if (f.Closed || cancelledServe.ContainsKey(id)) return;
                        int n = (int)Math.Min(ChunkNow, it.blob.Length - p);
                        f.Send(Msg.FILE_CHUNK, new W().U8(idb.Length).Raw(idb).U32((uint)idx).U64((ulong)p).Raw(it.blob, (int)p, n).Done());
                        p += n;
                        if (it.blob.Length > 1024 * 1024) YieldToInput(n);
                    }
                    f.Send(Msg.FILE_END, new W().U8(idb.Length).Raw(idb).U32((uint)idx).U64((ulong)it.blob.Length).Done());
                    return;
                }
                if (!File.Exists(it.full)) throw new IOException("源文件不在了：" + it.full);
                using (FileStream fs = new FileStream(it.full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                {
                    if (fs.Length < it.size) throw new IOException("源文件变短了");
                    fs.Seek(off, SeekOrigin.Begin);
                    byte[] buf = new byte[Chunk]; long p = off; int n;
                    while ((n = fs.Read(buf, 0, ChunkNow)) > 0)
                    {
                        if (f.Closed || cancelledServe.ContainsKey(id)) return;
                        f.Send(Msg.FILE_CHUNK, new W().U8(idb.Length).Raw(idb).U32((uint)idx).U64((ulong)p).Raw(buf, 0, n).Done());
                        p += n;
                        if (it.size > 1024 * 1024) YieldToInput(n);
                    }
                    f.Send(Msg.FILE_END, new W().U8(idb.Length).Raw(idb).U32((uint)idx).U64((ulong)p).Done());
                }
            }
            catch (Exception e)
            {
                Log.W("提供文件失败：" + e.Message);
                if (!f.Closed) f.Send(Msg.FILE_ERR, new W().U8(idb.Length).Raw(idb).U32((uint)idx).Raw(Encoding.UTF8.GetBytes(e.Message)).Done());
            }
        }

        // ---------------- 拉取 ----------------
        static string SafeRel(string p)
        {
            string[] parts = p.Replace('\\', '/').Split(new char[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
            List<string> ok = new List<string>();
            foreach (string s in parts)
            {
                string t = s.TrimEnd(' ', '.');   // Windows 会把「.. 」「...」这类尾随空格/点吃掉，先按它的规则判
                if (t == "" || t == "." || t == "..") throw new IOException("路径不安全：" + p);
                string clean = t; foreach (char c in Path.GetInvalidFileNameChars()) clean = clean.Replace(c, '_');
                ok.Add(clean);
            }
            if (ok.Count == 0) throw new IOException("空路径");
            return string.Join("\\", ok.ToArray());
        }

        static string Unique(string path)
        {
            if (!File.Exists(path) && !Directory.Exists(path)) return path;
            string dir = Path.GetDirectoryName(path), name = Path.GetFileNameWithoutExtension(path), ext = Path.GetExtension(path);
            for (int i = 1; ; i++) { string p = Path.Combine(dir, name + " (" + i + ")" + ext); if (!File.Exists(p) && !Directory.Exists(p)) return p; }
        }

        /// 剪贴板来了新东西：取消所有还在拉的剪贴板任务（拖过来的文件不取消）
        public static void CancelClipboardPulls()
        {
            List<PullJob> l; lock (g) l = active.FindAll(delegate (PullJob j) { return j.IsClipboard && !j.Cancelled; });
            foreach (PullJob j in l)
            {
                j.Cancelled = true;
                Connection f = Peer.FileConn;
                byte[] idb = Encoding.UTF8.GetBytes(j.O.id);
                if (f != null && !f.Closed) f.Send(Msg.FILE_CANCEL, new W().U8(idb.Length).Raw(idb).Done());
                foreach (var kv in routes) if (kv.Key.StartsWith(j.O.id + "|")) kv.Value.TryAdd(Tuple.Create((byte)0, (byte[])null));
                Log.I("新剪贴板来了，取消旧的拉取 " + j.O.kind + " " + j.O.id);
            }
        }

        /// 拉一个通告（每个任务自己一个线程，互不排队）。destDir = null 表示拉进内存（只取第 0 项）。完成后回调 (成功, 顶层路径列表, 内存数据)
        public static void Pull(Offer o, string destDir, bool uniqueTop, Action<bool, List<string>, byte[]> done)
        {
            PullJob job = new PullJob(); job.O = o; job.IsClipboard = o.kind != "drop";
            lock (g) active.Add(job);
            Thread th = new Thread(delegate ()
            {
                try { RunPull(job, destDir, uniqueTop, done); }
                catch (Exception e) { Log.E("拉取任务出错：" + e); }
                finally { lock (g) active.Remove(job); }
            });
            th.IsBackground = true; th.Name = "pull-" + o.kind; th.Start();
        }

        static void RunPull(PullJob job, string destDir, bool uniqueTop, Action<bool, List<string>, byte[]> done)
        {
            Offer o = job.O;
            List<string> tops = new List<string>(); byte[] mem = null; bool ok = true;
            Dictionary<string, string> topMap = new Dictionary<string, string>();
            bool big = o.total > 20 * 1024 * 1024;
            if (big) Tray.Notify("正在从 Mac 接收 " + o.items.Count + " 项，共 " + (o.total / 1048576) + " MB");
            long doneBytes = 0;
            foreach (OfferItem it in o.items)
            {
                if (job.Cancelled) { ok = false; break; }
                try
                {
                    if (destDir == null)
                    {
                        MemoryStream ms = new MemoryStream();
                        ok = PullItem(job, it, ms) && ok; mem = ms.ToArray(); break;
                    }
                    string rel = SafeRel(it.path);
                    string top = rel.Split('\\')[0];
                    string mappedTop;
                    if (!topMap.TryGetValue(top, out mappedTop))
                    {
                        string full = Path.Combine(destDir, top);
                        mappedTop = Path.GetFileName(uniqueTop ? Unique(full) : full);
                        topMap[top] = mappedTop; tops.Add(Path.Combine(destDir, mappedTop));
                    }
                    string target = Path.GetFullPath(Path.Combine(destDir, mappedTop + rel.Substring(top.Length)));
                    string root = Path.GetFullPath(destDir).TrimEnd('\\') + "\\";
                    if (!target.StartsWith(root, StringComparison.OrdinalIgnoreCase)) throw new IOException("路径跑出目标目录：" + it.path);
                    if (it.dir) { Directory.CreateDirectory(target); continue; }
                    Directory.CreateDirectory(Path.GetDirectoryName(target));
                    string part = target + ".part";
                    if (File.Exists(part) && new FileInfo(part).Length > it.size) File.Delete(part);
                    bool got;
                    using (FileStream fs = new FileStream(part, FileMode.Append, FileAccess.Write)) got = PullItem(job, it, fs);
                    if (got) { if (File.Exists(target)) File.Delete(target); File.Move(part, target); }
                    else { ok = false; if (job.Cancelled) try { File.Delete(part); } catch { } }
                    doneBytes += it.size;
                    Progress = o.total > 0 ? (doneBytes * 100 / Math.Max(1, o.total)) + "%" : "";
                }
                catch (Exception e) { Log.W("拉取 " + it.path + " 失败：" + e.Message); ok = false; }
            }
            Progress = "";
            if (job.Cancelled) { Log.I("拉取已取消：" + o.kind + " " + o.id); return; }
            if (big) Tray.Notify(ok ? "接收完成" : "接收有失败的项，看日志");
            done(ok, tops, mem);
        }

        static bool PullItem(PullJob job, OfferItem it, Stream dst)
        {
            Offer o = job.O;
            byte[] idb = Encoding.UTF8.GetBytes(o.id);
            string key = o.id + "|" + it.i;
            var q = new BlockingCollection<Tuple<byte, byte[]>>();
            routes[key] = q;
            try
            {
                for (int attempt = 0; attempt < 8 && !job.Cancelled; attempt++)
                {
                    Connection f = Peer.FileConn;
                    if (f == null || f.Closed) { channelUp.WaitOne(20000); f = Peer.FileConn; if (f == null || f.Closed) continue; }
                    Tuple<byte, byte[]> junk; while (q.TryTake(out junk)) { }
                    f.Send(Msg.FILE_GET, new W().U8(idb.Length).Raw(idb).U32((uint)it.i).U64((ulong)dst.Length).Done());
                    while (!job.Cancelled)
                    {
                        Tuple<byte, byte[]> m;
                        if (!q.TryTake(out m, 30000)) { Log.W("拉取 30 秒没数据，重试"); break; }
                        if (m.Item1 == 0) { if (!job.Cancelled) Log.W("文件通道断了，等重连续传（已收 " + dst.Length + " 字节）"); break; }
                        R r = new R(m.Item2); r.Str8(); r.U32();
                        if (m.Item1 == Msg.FILE_ERR) { Log.W("对方说：" + Encoding.UTF8.GetString(r.Rest())); return false; }
                        ulong off = r.U64();
                        if (m.Item1 == Msg.FILE_END) { if ((long)off == dst.Length) return true; Log.W("大小对不上：" + off + " vs " + dst.Length); return false; }
                        if ((long)off < dst.Length) continue;   // 上一次请求还在路上的重复块，丢掉
                        if ((long)off > dst.Length) { Log.W("块位置跳了（" + off + " vs " + dst.Length + "），重新请求"); break; }
                        byte[] data = r.Rest(); dst.Write(data, 0, data.Length);
                    }
                }
                return false;
            }
            finally { BlockingCollection<Tuple<byte, byte[]>> x; routes.TryRemove(key, out x); }
        }

        public static void PruneClipCache(int keep)
        {
            try
            {
                if (!Directory.Exists(Paths.ClipDir)) return;
                DirectoryInfo[] ds = new DirectoryInfo(Paths.ClipDir).GetDirectories();
                Array.Sort(ds, delegate (DirectoryInfo a, DirectoryInfo b) { return b.CreationTimeUtc.CompareTo(a.CreationTimeUtc); });
                for (int i = keep; i < ds.Length; i++) { try { ds[i].Delete(true); } catch { } }
            }
            catch { }
        }
    }
}
