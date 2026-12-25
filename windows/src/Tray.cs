// 托盘图标、菜单、通知、配对弹窗
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace DuoInput
{
    public static class Tray
    {
        static NotifyIcon icon;
        static Control ui;
        static ToolStripMenuItem statusItem, autoItem;
        static string lastState = "";
        static Icon curIcon;

        public static void Init()
        {
            ui = new Control(); ui.CreateControl(); IntPtr force = ui.Handle;
            ContextMenuStrip menu = new ContextMenuStrip();
            statusItem = new ToolStripMenuItem("正在找 Mac…"); statusItem.Enabled = false; menu.Items.Add(statusItem);
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("设置…", null, delegate { SettingsForm.ShowOnce(); });
            menu.Items.Add("锁定两台电脑", null, delegate { if (Peer.Ready) Peer.Out.Add(Msg.LOCK, null); Native.LockWorkStation(); });
            menu.Items.Add(new ToolStripSeparator());
            autoItem = new ToolStripMenuItem("开机自启（装到本机）"); autoItem.Click += delegate { ToggleInstall(); }; menu.Items.Add(autoItem);
            menu.Items.Add("重新配对", null, delegate
            {
                if (MessageBox.Show("清掉已配对的 Mac，下次连接时重新核对 6 位码？", "DeskLink", MessageBoxButtons.YesNo) == DialogResult.Yes)
                { Trust.Clear(); Connection c = Peer.Main; if (c != null) c.Close("重新配对"); }
            });
            menu.Items.Add("打开日志文件夹", null, delegate { Process.Start("explorer.exe", "\"" + Paths.LogDir + "\""); });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("退出", null, delegate { Application.Exit(); });
            menu.Opening += delegate { autoItem.Checked = SystemHelper.IsInstalled(); };
            icon = new NotifyIcon(); icon.ContextMenuStrip = menu; icon.Visible = true;
            icon.DoubleClick += delegate { SettingsForm.ShowOnce(); };
            Update();
        }

        static void ToggleInstall()
        {
            if (SystemHelper.IsInstalled())
            {
                if (MessageBox.Show("取消开机自启并从本机卸载？（设置和配对会保留）", "DeskLink", MessageBoxButtons.YesNo) != DialogResult.Yes) return;
                SystemHelper.RunElevated("--uninstall");
            }
            else
            {
                int r = SystemHelper.RunElevated("--install");   // 一律交给管理员子进程装：它会结束本进程并拉起安装版
                if (r == 0) { Notify("已装好：开机自启 + 锁屏/管理员窗口可控。正在切换到安装版…"); Application.Exit(); }
                else if (r == -1) Notify("没装：UAC 弹窗被取消了");
                else Notify("安装没完全成功，看日志");
            }
        }

        public static void Ui(Action a)
        {
            Control c = ui; if (c == null || c.IsDisposed) return;
            try { if (c.InvokeRequired) c.BeginInvoke(a); else a(); } catch (Exception e) { Log.W("UI 调用失败：" + e.Message); }
        }

        public static T UiSync<T>(Func<T> f)
        {
            Control c = ui; if (c == null) return default(T);
            return c.InvokeRequired ? (T)c.Invoke(f) : f();
        }

        public static void Refresh() { Ui(Update); }

        public static void Notify(string text) { Ui(delegate { if (icon != null) icon.ShowBalloonTip(3000, "DeskLink", text, ToolTipIcon.Info); }); Log.I("通知：" + text); }

        static string StateText(out Color color)
        {
            Connection c = Peer.Main;
            if (c == null || c.Closed) { color = Color.Gray; return "未连接（正在找 Mac）"; }
            if (!Peer.Ready) { color = Color.Orange; return "等待配对：" + c.PeerName; }
            string net = Peer.IsLan(c.RemoteAddr) ? "局域网" : "Tailscale";
            string rtt = Peer.RttMs >= 0 ? " · " + Peer.RttMs + "ms" : "";
            switch (Peer.Mode)
            {
                case Mode.Remote: color = Color.DodgerBlue; return "正在控制 " + c.PeerName + "（" + net + rtt + "）";
                case Mode.Controlled: color = Color.MediumPurple; return c.PeerName + " 正在控制本机（" + net + rtt + "）";
                default: color = Color.SeaGreen; return "已连接 " + c.PeerName + "（" + net + rtt + "）";
            }
        }

        static void Update()
        {
            if (icon == null) return;
            Color col; string s = StateText(out col);
            string prog = Files.Progress; if (prog.Length > 0) s += " · 传输 " + prog;
            statusItem.Text = s;
            string tip = "DeskLink · " + s; icon.Text = tip.Length > 63 ? tip.Substring(0, 63) : tip;
            string key = col.ToArgb().ToString();
            if (key != lastState)
            {
                lastState = key;
                Icon old = curIcon; curIcon = MakeIcon(col); icon.Icon = curIcon; if (old != null) old.Dispose();
            }
        }

        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern IntPtr LoadImage(IntPtr hInst, IntPtr name, uint type, int cx, int cy, uint load);
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
        static Bitmap appIcon;

        /// 托盘图标 = 程序图标（丝带 D）+ 右下角一个状态圆点（灰没连上 / 橙等配对 / 绿已连上 / 蓝控制 Mac / 紫被 Mac 控制）
        static Icon MakeIcon(Color c)
        {
            if (appIcon == null)
            {
                // csc /win32icon 嵌进去的图标资源号是 32512
                IntPtr h = LoadImage(Native.GetModuleHandle(null), new IntPtr(32512), 1, 32, 32, 0);
                if (h != IntPtr.Zero) { using (Icon i = Icon.FromHandle(h)) appIcon = i.ToBitmap(); DestroyIcon(h); }
            }
            using (Bitmap b = new Bitmap(32, 32))
            {
                using (Graphics g = Graphics.FromImage(b))
                {
                    g.SmoothingMode = SmoothingMode.AntiAlias; g.Clear(Color.Transparent);
                    if (appIcon != null) g.DrawImage(appIcon, 0, 0, 32, 32);
                    else using (Brush bg = new SolidBrush(Color.FromArgb(20, 20, 28))) g.FillEllipse(bg, 1, 1, 30, 30);
                    using (Brush br = new SolidBrush(c)) g.FillEllipse(br, 18, 18, 13, 13);
                    using (Pen p = new Pen(Color.White, 2f)) g.DrawEllipse(p, 18, 18, 13, 13);
                }
                IntPtr hi = b.GetHicon();
                using (Icon tmp = Icon.FromHandle(hi)) { Icon copy = (Icon)tmp.Clone(); DestroyIcon(hi); return copy; }
            }
        }

        /// 配对确认：阻塞调用线程直到用户点
        public static bool AskPair(Connection conn)
        {
            string code = conn.PairCode, peerName = conn.PeerName;
            return UiSync<bool>(delegate
            {
                using (Form f = new Form())
                {
                    f.Text = "DeskLink 配对"; f.TopMost = true; f.StartPosition = FormStartPosition.CenterScreen;
                    f.FormBorderStyle = FormBorderStyle.FixedDialog; f.MaximizeBox = f.MinimizeBox = false;
                    f.AutoScaleMode = AutoScaleMode.Dpi; f.AutoScaleDimensions = new SizeF(96, 96); f.ClientSize = new Size(380, 220);
                    Label a = new Label(); a.Text = "要和「" + peerName + "」配对。两台电脑上的数字一样吗？"; a.SetBounds(20, 16, 340, 40);
                    Label c = new Label(); c.Text = code.Substring(0, 3) + " " + code.Substring(3); c.Font = new Font("Segoe UI", 30, FontStyle.Bold); c.TextAlign = ContentAlignment.MiddleCenter; c.SetBounds(20, 60, 340, 70);
                    Button yes = new Button(); yes.Text = "一样，配对"; yes.DialogResult = DialogResult.Yes; yes.SetBounds(60, 150, 120, 40);
                    Button no = new Button(); no.Text = "不一样"; no.DialogResult = DialogResult.No; no.SetBounds(200, 150, 120, 40);
                    f.Controls.AddRange(new Control[] { a, c, yes, no }); f.AcceptButton = yes; f.CancelButton = no;
                    f.Shown += delegate { f.Activate(); };
                    // 连接断了（超时/对方拒绝）弹窗自己关掉，不会叠一堆旧窗口
                    Timer watch = new Timer(); watch.Interval = 500; watch.Tick += delegate { if (conn.Closed) { watch.Stop(); f.DialogResult = DialogResult.No; } }; watch.Start();
                    f.FormClosed += delegate { watch.Stop(); watch.Dispose(); };
                    return f.ShowDialog() == DialogResult.Yes;
                }
            });
        }

        public static void Dispose() { if (icon != null) { icon.Visible = false; icon.Dispose(); } }
    }
}
