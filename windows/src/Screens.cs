// 显示器几何：逐块建模，算「朝向对方的边」、进入点、夹紧
using System;
using System.Collections.Generic;

namespace DuoInput
{
    public enum Side { Left, Right, Top, Bottom }

    public sealed class Mon { public RECT R; public double Scale; public bool Primary; }

    public sealed class Screens
    {
        public readonly List<Mon> Mons = new List<Mon>();
        public RECT Union;

        public static Side Opposite(Side s) { return s == Side.Left ? Side.Right : s == Side.Right ? Side.Left : s == Side.Top ? Side.Bottom : Side.Top; }
        public static Side ParseSide(string s) { switch ((s ?? "").ToLowerInvariant()) { case "left": return Side.Left; case "top": return Side.Top; case "bottom": return Side.Bottom; default: return Side.Right; } }
        public static string SideName(Side s) { return s.ToString().ToLowerInvariant(); }

        public static Screens Load()
        {
            Screens sc = new Screens();
            Native.EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, delegate (IntPtr h, IntPtr dc, ref RECT r, IntPtr d)
            {
                MONITORINFOEX mi = new MONITORINFOEX(); mi.cbSize = System.Runtime.InteropServices.Marshal.SizeOf(typeof(MONITORINFOEX));
                Native.GetMonitorInfo(h, ref mi);
                uint dx, dy; double scale = 1.0;
                try { if (Native.GetDpiForMonitor(h, 0, out dx, out dy) == 0 && dx > 0) scale = dx / 96.0; } catch { }
                Mon m = new Mon(); m.R = mi.rcMonitor; m.Scale = scale; m.Primary = (mi.dwFlags & 1) != 0;
                sc.Mons.Add(m); return true;
            }, IntPtr.Zero);
            if (sc.Mons.Count == 0)
            {
                Mon m = new Mon(); m.R.Right = Native.GetSystemMetrics(0); m.R.Bottom = Native.GetSystemMetrics(1); m.Scale = 1; m.Primary = true; sc.Mons.Add(m);
            }
            sc.Union = sc.Mons[0].R;
            foreach (Mon m in sc.Mons)
            {
                sc.Union.Left = Math.Min(sc.Union.Left, m.R.Left); sc.Union.Top = Math.Min(sc.Union.Top, m.R.Top);
                sc.Union.Right = Math.Max(sc.Union.Right, m.R.Right); sc.Union.Bottom = Math.Max(sc.Union.Bottom, m.R.Bottom);
            }
            return sc;
        }

        public Mon At(int x, int y)
        {
            foreach (Mon m in Mons) if (x >= m.R.Left && x < m.R.Right && y >= m.R.Top && y < m.R.Bottom) return m;
            return null;
        }

        public Mon Primary { get { foreach (Mon m in Mons) if (m.Primary) return m; return Mons[0]; } }

        public POINT Center { get { Mon m = Primary; POINT p; p.X = (m.R.Left + m.R.Right) / 2; p.Y = (m.R.Top + m.R.Bottom) / 2; return p; } }

        /// 这块显示器在 side 方向上有没有紧挨着的另一块（在 y/x 处）
        bool HasNeighbor(Mon m, Side side, int x, int y)
        {
            foreach (Mon n in Mons)
            {
                if (n == m) continue;
                switch (side)
                {
                    case Side.Right: if (Math.Abs(n.R.Left - m.R.Right) <= 2 && y >= n.R.Top && y < n.R.Bottom) return true; break;
                    case Side.Left: if (Math.Abs(n.R.Right - m.R.Left) <= 2 && y >= n.R.Top && y < n.R.Bottom) return true; break;
                    case Side.Bottom: if (Math.Abs(n.R.Top - m.R.Bottom) <= 2 && x >= n.R.Left && x < n.R.Right) return true; break;
                    case Side.Top: if (Math.Abs(n.R.Bottom - m.R.Top) <= 2 && x >= n.R.Left && x < n.R.Right) return true; break;
                }
            }
            return false;
        }

        /// 点 (x,y) 是否贴在 side 方向的外边上（tol 像素内）
        public bool AtOuterEdge(int x, int y, Side side, int tol)
        {
            Mon m = At(x, y);
            if (m == null) return false;
            bool at;
            switch (side)
            {
                case Side.Right: at = x >= m.R.Right - 1 - tol; break;
                case Side.Left: at = x <= m.R.Left + tol; break;
                case Side.Bottom: at = y >= m.R.Bottom - 1 - tol; break;
                default: at = y <= m.R.Top + tol; break;
            }
            return at && !HasNeighbor(m, side, x, y);
        }

        /// 沿边位置 0..1
        public float PosOnEdge(int x, int y, Side side)
        {
            double v;
            if (side == Side.Left || side == Side.Right) v = (y - Union.Top) / (double)Math.Max(1, Union.Bottom - Union.Top);
            else v = (x - Union.Left) / (double)Math.Max(1, Union.Right - Union.Left);
            return (float)Math.Max(0, Math.Min(1, v));
        }

        /// 是否在角落（屏蔽四角用）
        public bool InCorner(int x, int y, int size)
        {
            Mon m = At(x, y); if (m == null) return false;
            bool nearX = x - m.R.Left < size || m.R.Right - 1 - x < size;
            bool nearY = y - m.R.Top < size || m.R.Bottom - 1 - y < size;
            return nearX && nearY;
        }

        /// 从 side 边的 pos 处进来时，光标放在哪（往里缩 inset 像素）
        public POINT EntryPoint(Side side, float pos, int inset)
        {
            POINT p;
            bool vertical = side == Side.Left || side == Side.Right;
            int along = vertical ? Union.Top + (int)(pos * (Union.Bottom - Union.Top)) : Union.Left + (int)(pos * (Union.Right - Union.Left));
            Mon best = null; int bestEdge = 0; int bestDist = int.MaxValue;
            foreach (Mon m in Mons)
            {
                int lo = vertical ? m.R.Top : m.R.Left, hi = vertical ? m.R.Bottom - 1 : m.R.Right - 1;
                int dist = along < lo ? lo - along : along > hi ? along - hi : 0;
                int edge = side == Side.Right ? m.R.Right : side == Side.Left ? -m.R.Left : side == Side.Bottom ? m.R.Bottom : -m.R.Top;
                if (dist < bestDist || (dist == bestDist && edge > bestEdge)) { best = m; bestDist = dist; bestEdge = edge; }
            }
            int lo2 = vertical ? best.R.Top : best.R.Left, hi2 = vertical ? best.R.Bottom - 1 : best.R.Right - 1;
            along = Math.Max(lo2, Math.Min(hi2, along));
            switch (side)
            {
                case Side.Right: p.X = best.R.Right - 1 - inset; p.Y = along; break;
                case Side.Left: p.X = best.R.Left + inset; p.Y = along; break;
                case Side.Bottom: p.X = along; p.Y = best.R.Bottom - 1 - inset; break;
                default: p.X = along; p.Y = best.R.Top + inset; break;
            }
            return p;
        }

        /// 夹到最近的显示器里
        public POINT Clamp(double x, double y)
        {
            POINT best = new POINT(); double bd = double.MaxValue;
            foreach (Mon m in Mons)
            {
                double cx = Math.Max(m.R.Left, Math.Min(m.R.Right - 1, x));
                double cy = Math.Max(m.R.Top, Math.Min(m.R.Bottom - 1, y));
                double d = (cx - x) * (cx - x) + (cy - y) * (cy - y);
                if (d < bd) { bd = d; best.X = (int)Math.Round(cx); best.Y = (int)Math.Round(cy); }
            }
            return best;
        }

        public double ScaleAt(int x, int y) { Mon m = At(x, y); return m == null ? Primary.Scale : m.Scale; }
    }
}
