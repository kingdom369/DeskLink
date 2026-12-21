// 剪贴板同步：监听本机变化 → 通告对方；收到对方通告 → 拉数据写进本机剪贴板
using System;
using System.Collections.Generic;
using System.Collections.Specialized;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Text;
using System.Windows.Forms;
using System.Web.Script.Serialization;

namespace DuoInput
{
    public static class Clip
    {
        sealed class Watcher : NativeWindow
        {
            public Watcher() { CreateParams cp = new CreateParams(); cp.Parent = Native.HWND_MESSAGE; CreateHandle(cp); Native.AddClipboardFormatListener(Handle); }
            protected override void WndProc(ref Message m)
            {
                if (m.Msg == Native.WM_CLIPBOARDUPDATE) Changed();
                base.WndProc(ref m);
            }
        }

        static Watcher watcher;
        static System.Windows.Forms.Timer debounce;
        static uint ignoreSeq;
        static Offer pendingFiles;
        static readonly object g = new object();
        public static string LastEvent = "";

        /// 在 UI 线程上调用
        public static void Init()
        {
            watcher = new Watcher();
            debounce = new System.Windows.Forms.Timer(); debounce.Interval = 250;
            debounce.Tick += delegate { debounce.Stop(); try { Capture(); } catch (Exception e) { Log.W("读剪贴板失败：" + e.Message); } };
            Files.PruneClipCache(3);
        }

        static void Changed()
        {
            if (Native.GetClipboardSequenceNumber() == ignoreSeq) return;
            debounce.Stop(); debounce.Start();
        }

        static IDataObject GetData()
        {
            for (int i = 0; i < 5; i++) { try { return Clipboard.GetDataObject(); } catch { System.Threading.Thread.Sleep(50); } }
            return null;
        }

        static void Capture()
        {
            if (!Peer.Ready) return;
            if (Native.GetClipboardSequenceNumber() == ignoreSeq) return;
            Settings s = Settings.Current;
            IDataObject d = GetData(); if (d == null) return;
            Offer o = new Offer(); o.id = Guid.NewGuid().ToString("N");
            if (s.clipFiles && d.GetDataPresent(DataFormats.FileDrop))
            {
                string[] paths = d.GetData(DataFormats.FileDrop) as string[];
                if (paths == null || paths.Length == 0) return;
                o.kind = "files"; Expand(o, paths);
                if (o.total > s.fileLimitMB * 1048576L) { Tray.Notify("复制的文件超过 " + s.fileLimitMB + " MB 上限，没同步"); return; }
            }
            else if (s.clipImage && (d.GetDataPresent("PNG") || d.GetDataPresent(DataFormats.Bitmap) || d.GetDataPresent(DataFormats.Dib)))
            {
                byte[] png = null;
                if (d.GetDataPresent("PNG")) { MemoryStream ms = d.GetData("PNG") as MemoryStream; if (ms != null) png = ms.ToArray(); }
                if (png == null) { Image img = Clipboard.GetImage(); if (img == null) return; using (MemoryStream ms = new MemoryStream()) { img.Save(ms, ImageFormat.Png); png = ms.ToArray(); } img.Dispose(); }
                o.kind = "image"; OfferItem it = new OfferItem(); it.i = 0; it.path = "clipboard.png"; it.size = png.Length; it.blob = png; o.items.Add(it); o.total = png.Length;
            }
            else if (s.clipText && d.GetDataPresent(DataFormats.UnicodeText))
            {
                string t = d.GetData(DataFormats.UnicodeText) as string; if (t == null) return;
                byte[] utf = Encoding.UTF8.GetBytes(t);
                o.kind = "text";
                if (utf.Length <= 256 * 1024) o.text = t;
                else { OfferItem it = new OfferItem(); it.i = 0; it.path = "clipboard.txt"; it.size = utf.Length; it.blob = utf; o.items.Add(it); o.total = utf.Length; }
            }
            else return;
            Send(o);
        }

        static void Expand(Offer o, string[] paths)
        {
            foreach (string p in paths)
            {
                string name = Path.GetFileName(p.TrimEnd('\\'));
                if (Directory.Exists(p)) Walk(o, p, name);
                else if (File.Exists(p)) AddFile(o, p, name);
            }
        }

        static void Walk(Offer o, string dir, string rel)
        {
            OfferItem d = new OfferItem(); d.i = o.items.Count; d.path = rel; d.dir = true; o.items.Add(d);
            foreach (string f in Directory.GetFiles(dir)) AddFile(o, f, rel + "/" + Path.GetFileName(f));
            foreach (string sub in Directory.GetDirectories(dir)) Walk(o, sub, rel + "/" + Path.GetFileName(sub));
        }

        static void AddFile(Offer o, string full, string rel)
        {
            OfferItem it = new OfferItem(); it.i = o.items.Count; it.path = rel; it.full = full; it.size = new FileInfo(full).Length;
            o.items.Add(it); o.total += it.size;
        }

        static void Send(Offer o)
        {
            Connection c = Peer.Main;
            if (c == null || !Peer.Ready) return;
            JavaScriptSerializer js = new JavaScriptSerializer(); js.MaxJsonLength = 64 * 1024 * 1024;
            byte[] json = Encoding.UTF8.GetBytes(js.Serialize(o));
            if (json.Length > 4 * 1024 * 1024) { Tray.Notify("复制的文件太多（清单超过 4MB），没同步"); return; }
            Files.Register(o);
            Peer.Out.Add(Msg.CLIP, json);
            LastEvent = "发出 " + o.kind + " " + (o.text != null ? o.text.Length + " 字" : o.items.Count + " 项 " + o.total + " 字节");
            Log.I("剪贴板 → Mac：" + LastEvent);
        }

        public static void SendDrop(string[] paths)
        {
            Offer o = new Offer(); o.id = Guid.NewGuid().ToString("N"); o.kind = "drop"; Expand(o, paths);
            if (o.items.Count == 0) return;
            Send(o);
            Tray.Notify("正在把 " + paths.Length + " 项发到 Mac 的「下载」文件夹");
        }

        // ---------------- 收 ----------------
        public static void OnOffer(string json)
        {
            JavaScriptSerializer js = new JavaScriptSerializer(); js.MaxJsonLength = 8 * 1024 * 1024;
            Offer o = js.Deserialize<Offer>(json);
            if (o == null || o.kind == null) return;
            if (o.id == null || !System.Text.RegularExpressions.Regex.IsMatch(o.id, "^[0-9A-Za-z-]{1,64}$")) { Log.W("剪贴板通告编号不合法，丢弃：" + o.id); return; }
            if (o.items == null) o.items = new List<OfferItem>();
            Settings s = Settings.Current;
            if (o.kind != "drop") { Files.CancelClipboardPulls(); lock (g) pendingFiles = null; }   // 新剪贴板顶掉旧的
            LastEvent = "收到 " + o.kind;
            Log.I("Mac → 剪贴板：" + o.kind + " " + o.items.Count + " 项");
            switch (o.kind)
            {
                case "text":
                    if (!s.clipText) return;
                    if (o.text != null) Tray.Ui(delegate { SetText(o.text); });
                    else Files.Pull(o, null, false, delegate (bool ok, List<string> tops, byte[] mem) { if (ok && mem != null) Tray.Ui(delegate { SetText(Encoding.UTF8.GetString(mem)); }); });
                    break;
                case "image":
                    if (!s.clipImage) return;
                    Files.Pull(o, null, false, delegate (bool ok, List<string> tops, byte[] mem) { if (ok && mem != null) Tray.Ui(delegate { SetImage(mem); }); });
                    break;
                case "files":
                    if (!s.clipFiles) return;
                    if (o.total > s.fileLimitMB * 1048576L) { Tray.Notify("Mac 复制的文件超过上限，没同步"); return; }
                    lock (g) pendingFiles = o;
                    if (Peer.Mode != Mode.Remote) OnBecameActive();
                    break;
                case "drop":
                    Files.Pull(o, Paths.Downloads, true, delegate (bool ok, List<string> tops, byte[] mem)
                    {
                        if (tops.Count > 0) Process.Start("explorer.exe", "/select,\"" + tops[0] + "\"");
                        Tray.Notify(ok ? "收到 Mac 拖过来的 " + tops.Count + " 项，在「下载」里" : "有文件没收全，看日志");
                    });
                    break;
            }
        }

        /// 光标来到本机（被控进入 / 从远控回来）时调用：拉待领的文件
        public static void OnBecameActive()
        {
            Offer o;
            lock (g) { o = pendingFiles; pendingFiles = null; }
            if (o == null) return;
            string dir = Path.Combine(Paths.ClipDir, o.id);
            Directory.CreateDirectory(dir);
            Files.Pull(o, dir, false, delegate (bool ok, List<string> tops, byte[] mem)
            {
                if (tops.Count == 0) return;
                Tray.Ui(delegate
                {
                    StringCollection sc = new StringCollection(); foreach (string t in tops) sc.Add(t);
                    DataObject d = new DataObject(); d.SetFileDropList(sc);
                    d.SetData("Preferred DropEffect", new MemoryStream(BitConverter.GetBytes(1)));
                    SetData(d);
                    Files.PruneClipCache(3);
                });
                if (!ok) Tray.Notify("有文件没收全，看日志");
            });
        }

        static void SetData(DataObject d)
        {
            for (int i = 0; i < 5; i++)
            {
                try { Clipboard.SetDataObject(d, true, 3, 50); ignoreSeq = Native.GetClipboardSequenceNumber(); return; }
                catch { System.Threading.Thread.Sleep(50); }
            }
            Log.W("写剪贴板失败");
        }

        static void SetText(string t) { DataObject d = new DataObject(); d.SetData(DataFormats.UnicodeText, t); SetData(d); }

        static void SetImage(byte[] png)
        {
            DataObject d = new DataObject();
            d.SetData("PNG", false, new MemoryStream(png));
            try { using (MemoryStream ms = new MemoryStream(png)) d.SetImage(new Bitmap(Image.FromStream(ms))); } catch (Exception e) { Log.W("图片解不开：" + e.Message); }
            SetData(d);
        }
    }
}
