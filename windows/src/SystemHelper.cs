// 安装/卸载（开机自启 + SYSTEM 小助手）、SYSTEM 启动器、注入小助手
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;

namespace DuoInput
{
    public static class SystemHelper
    {
        public static string InstallDir { get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "DuoInput"); } }
        public static string InstalledExe { get { return Path.Combine(InstallDir, "DuoInput.exe"); } }
        public const string TaskMain = @"\DuoInput\DuoInput", TaskSystem = @"\DuoInput\DuoInput-System";

        public static bool IsElevated()
        {
            using (WindowsIdentity id = WindowsIdentity.GetCurrent()) return new WindowsPrincipal(id).IsInRole(WindowsBuiltInRole.Administrator);
        }

        public static bool IsInstalled() { return File.Exists(InstalledExe) && Run("schtasks.exe", "/Query /TN \"" + TaskMain + "\"") == 0; }

        static int Run(string exe, string args)
        {
            ProcessStartInfo psi = new ProcessStartInfo(exe, args); psi.CreateNoWindow = true; psi.UseShellExecute = false;
            psi.RedirectStandardOutput = true; psi.RedirectStandardError = true;
            using (Process p = Process.Start(psi)) { string o = p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd(); p.WaitForExit(); if (p.ExitCode != 0) Log.W(exe + " " + args + " → " + p.ExitCode + " " + o.Trim()); return p.ExitCode; }
        }

        /// 以管理员身份重新运行自己（会弹一次 UAC）。返回子进程退出码，-1 = 用户取消
        public static int RunElevated(string args)
        {
            ProcessStartInfo psi = new ProcessStartInfo(Process.GetCurrentProcess().MainModule.FileName, args);
            psi.UseShellExecute = true; psi.Verb = "runas";
            try { using (Process p = Process.Start(psi)) { p.WaitForExit(); return p.ExitCode; } }
            catch (System.ComponentModel.Win32Exception) { return -1; }
        }

        static string Xml(string s) { return System.Security.SecurityElement.Escape(s); }

        static string TaskXml(bool system, string user)
        {
            string principal = system
                ? "<Principal id=\"A\"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal>"
                : "<Principal id=\"A\"><UserId>" + Xml(user) + "</UserId><LogonType>InteractiveToken</LogonType><RunLevel>HighestAvailable</RunLevel></Principal>";
            string trigger = system ? "<LogonTrigger><Enabled>true</Enabled></LogonTrigger>"
                                    : "<LogonTrigger><Enabled>true</Enabled><UserId>" + Xml(user) + "</UserId></LogonTrigger>";
            string arg = system ? "--system-launcher" : "";
            return "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\r\n" +
                "<Task version=\"1.2\" xmlns=\"http://schemas.microsoft.com/windows/2004/02/mit/task\">" +
                "<RegistrationInfo><Description>DuoInput：Windows 和 Mac 共用一套键盘鼠标</Description></RegistrationInfo>" +
                "<Triggers>" + trigger + "</Triggers><Principals>" + principal + "</Principals>" +
                "<Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>" +
                "<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries><AllowHardTerminate>true</AllowHardTerminate><StartWhenAvailable>true</StartWhenAvailable>" +
                "<IdleSettings><StopOnIdleEnd>false</StopOnIdleEnd><RestartOnIdle>false</RestartOnIdle></IdleSettings>" +
                "<AllowStartOnDemand>true</AllowStartOnDemand><Enabled>true</Enabled><Hidden>false</Hidden><ExecutionTimeLimit>PT0S</ExecutionTimeLimit><Priority>4</Priority>" +
                "<RestartOnFailure><Interval>PT1M</Interval><Count>999</Count></RestartOnFailure></Settings>" +
                "<Actions Context=\"A\"><Exec><Command>" + Xml(InstalledExe) + "</Command><Arguments>" + arg + "</Arguments><WorkingDirectory>" + Xml(InstallDir) + "</WorkingDirectory></Exec></Actions></Task>";
        }

        static void KillOthers()
        {
            int me = Process.GetCurrentProcess().Id;
            List<Process> all = new List<Process>(Process.GetProcessesByName("DuoInput")); all.AddRange(Process.GetProcessesByName("SharedKM")); // SharedKM = 改名前的旧版
            foreach (Process p in all)
            {
                if (p.Id == me) continue;
                try { p.Kill(); p.WaitForExit(3000); Log.I("停掉旧进程 PID " + p.Id); } catch (Exception e) { Log.W("停不掉 PID " + p.Id + "：" + e.Message); }
            }
        }

        /// 需要管理员。复制到 Program Files、建两个计划任务、启动。
        public static int Install()
        {
            if (!IsElevated()) return RunElevated("--install");
            Log.I("开始安装");
            string user = Environment.UserDomainName + "\\" + Environment.UserName;
            Run("schtasks.exe", "/End /TN \"" + TaskMain + "\""); Run("schtasks.exe", "/End /TN \"" + TaskSystem + "\"");
            RemoveOldSharedKM();
            KillOthers();
            Directory.CreateDirectory(InstallDir);
            string src = Process.GetCurrentProcess().MainModule.FileName;
            if (!string.Equals(Path.GetFullPath(src), Path.GetFullPath(InstalledExe), StringComparison.OrdinalIgnoreCase))
            {
                for (int i = 0; ; i++) { try { File.Copy(src, InstalledExe, true); break; } catch (IOException) { if (i > 20) throw; Thread.Sleep(250); } }
            }
            // 安装版的配置放 ProgramData（只有管理员能写），第一次安装时把开发期的身份/配对/设置搬过去
            Paths.EnsureSecureDir(Paths.Secure);
            // 先找改名前的安装版配置（ProgramData\SharedKM），再找本用户的配置（新名、旧名）
            string pd = Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), ad = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            string[] sources = { Path.Combine(pd, "SharedKM"), Paths.UserRoaming, Path.Combine(ad, "SharedKM") };
            foreach (string name in new string[] { "identity.bin", "trusted.json", "settings.json" })
            {
                string to = Path.Combine(Paths.Secure, name);
                if (File.Exists(to)) continue;
                foreach (string dir in sources)
                {
                    string from = Path.Combine(dir, name);
                    if (File.Exists(from)) { File.Copy(from, to); Log.I("搬配置：" + from + " → " + to); break; }
                }
            }
            // 计划任务 XML 写在只有管理员能写的安装目录里，不放用户临时目录（防被换掉）
            string tmp = Path.Combine(InstallDir, "task.xml");
            File.WriteAllText(tmp, TaskXml(false, user), Encoding.Unicode);
            int a = Run("schtasks.exe", "/Create /F /TN \"" + TaskMain + "\" /XML \"" + tmp + "\"");
            File.WriteAllText(tmp, TaskXml(true, user), Encoding.Unicode);
            int b = Run("schtasks.exe", "/Create /F /TN \"" + TaskSystem + "\" /XML \"" + tmp + "\"");
            File.Delete(tmp);
            Run("schtasks.exe", "/Run /TN \"" + TaskSystem + "\"");
            Run("schtasks.exe", "/Run /TN \"" + TaskMain + "\"");
            Log.I("安装完成：任务 " + a + "/" + b);
            return a == 0 && b == 0 ? 0 : 2;
        }

        /// 改名前的旧版（SharedKM）：停掉、删计划任务、删安装目录；配置留在 ProgramData\SharedKM 等搬完再说
        static void RemoveOldSharedKM()
        {
            const string oldMain = @"\SharedKM\SharedKM", oldSys = @"\SharedKM\SharedKM-System";
            if (Run("schtasks.exe", "/Query /TN \"" + oldMain + "\"") != 0 && Run("schtasks.exe", "/Query /TN \"" + oldSys + "\"") != 0) return;
            Log.I("发现改名前的旧版 SharedKM，先卸掉");
            Run("schtasks.exe", "/End /TN \"" + oldMain + "\""); Run("schtasks.exe", "/End /TN \"" + oldSys + "\"");
            Run("schtasks.exe", "/Delete /F /TN \"" + oldMain + "\""); Run("schtasks.exe", "/Delete /F /TN \"" + oldSys + "\"");
            Thread.Sleep(1000);
            KillOthers();
            string oldDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "SharedKM");
            for (int i = 0; i < 10 && Directory.Exists(oldDir); i++) { try { Directory.Delete(oldDir, true); Log.I("删掉旧安装目录 " + oldDir); } catch (Exception e) { if (i == 9) Log.W("删旧安装目录失败：" + e.Message); Thread.Sleep(500); } }
        }

        public static int Uninstall()
        {
            if (!IsElevated()) return RunElevated("--uninstall");
            Run("schtasks.exe", "/End /TN \"" + TaskMain + "\""); Run("schtasks.exe", "/End /TN \"" + TaskSystem + "\"");
            Run("schtasks.exe", "/Delete /F /TN \"" + TaskMain + "\""); Run("schtasks.exe", "/Delete /F /TN \"" + TaskSystem + "\"");
            KillOthers();
            try { if (Directory.Exists(InstallDir)) Directory.Delete(InstallDir, true); } catch (Exception e) { Log.W("删安装目录失败：" + e.Message); }
            Log.I("已卸载");
            return 0;
        }

        // ---------- SYSTEM 启动器：在会话 0 里跑，把注入小助手放进当前控制台会话 ----------
        public static int Launcher()
        {
            Log.I("SYSTEM 启动器开始");
            EnablePrivilege("SeTcbPrivilege");
            IntPtr child = IntPtr.Zero; uint childSession = uint.MaxValue;
            while (true)
            {
                uint sid = Native.WTSGetActiveConsoleSessionId();
                bool alive = child != IntPtr.Zero && Native.WaitForSingleObject(child, 0) == 0x102; // WAIT_TIMEOUT = 还活着
                if (sid != 0xFFFFFFFF && (!alive || childSession != sid))
                {
                    if (child != IntPtr.Zero)
                    {
                        if (alive) { TerminateProcess(child, 0); Native.WaitForSingleObject(child, 3000); Log.I("会话变了，结束旧小助手"); }
                        Native.CloseHandle(child); child = IntPtr.Zero;
                    }
                    child = LaunchInSession(sid);
                    childSession = sid;
                }
                Thread.Sleep(2000);
            }
        }

        static void EnablePrivilege(string name)
        {
            IntPtr tok;
            if (!Native.OpenProcessToken(Native.GetCurrentProcess(), 0x28, out tok)) return; // ADJUST_PRIVILEGES | QUERY
            TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES(); tp.PrivilegeCount = 1; tp.Attributes = 2;
            if (Native.LookupPrivilegeValue(null, name, out tp.Luid)) Native.AdjustTokenPrivileges(tok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
            Native.CloseHandle(tok);
        }

        static IntPtr LaunchInSession(uint sid)
        {
            IntPtr tok, dup;
            if (!Native.OpenProcessToken(Native.GetCurrentProcess(), 0xF01FF, out tok)) { Log.E("OpenProcessToken 失败 " + Marshal.GetLastWin32Error()); return IntPtr.Zero; }
            try
            {
                if (!Native.DuplicateTokenEx(tok, 0x02000000, IntPtr.Zero, 2, 1, out dup)) { Log.E("DuplicateTokenEx 失败 " + Marshal.GetLastWin32Error()); return IntPtr.Zero; }
                try
                {
                    uint s = sid;
                    if (!Native.SetTokenInformation(dup, 12, ref s, 4)) { Log.E("设置会话号失败 " + Marshal.GetLastWin32Error()); return IntPtr.Zero; }
                    STARTUPINFO si = new STARTUPINFO(); si.cb = Marshal.SizeOf(typeof(STARTUPINFO)); si.lpDesktop = "winsta0\\default";
                    PROCESS_INFORMATION pi;
                    string exe = Process.GetCurrentProcess().MainModule.FileName;
                    if (!Native.CreateProcessAsUser(dup, exe, "\"" + exe + "\" --injector", IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero, Path.GetDirectoryName(exe), ref si, out pi))
                    { Log.E("CreateProcessAsUser 失败 " + Marshal.GetLastWin32Error()); return IntPtr.Zero; }
                    Native.CloseHandle(pi.hThread);
                    Log.I("注入小助手已放进会话 " + sid + "，PID " + pi.dwProcessId);
                    return pi.hProcess;
                }
                finally { Native.CloseHandle(dup); }
            }
            finally { Native.CloseHandle(tok); }
        }

        // ---------- 注入小助手：SYSTEM 身份、在用户会话里，跟着当前输入桌面走 ----------
        static IntPtr curDesk = IntPtr.Zero; static string curDeskName = "";

        static void FollowInputDesktop()
        {
            IntPtr h = Native.OpenInputDesktop(0, false, 0x10000000); // GENERIC_ALL
            if (h == IntPtr.Zero) return;
            StringBuilder sb = new StringBuilder(256); int need;
            Native.GetUserObjectInformation(h, 2, sb, sb.Capacity * 2, out need); // UOI_NAME
            string name = sb.ToString();
            if (name == curDeskName) { Native.CloseDesktop(h); return; }
            if (Native.SetThreadDesktop(h))
            {
                if (curDesk != IntPtr.Zero) Native.CloseDesktop(curDesk);
                curDesk = h; curDeskName = name; Log.I("注入桌面切到：" + name);
            }
            else { Log.W("切桌面失败 " + Marshal.GetLastWin32Error()); Native.CloseDesktop(h); }
        }

        [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr h, uint code);

        /// 主线程是 STA（COM 会在上面建隐藏窗口，SetThreadDesktop 就会失败），所以注入循环放到一个干净的 MTA 线程里
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool ConvertStringSecurityDescriptorToSecurityDescriptor(string sddl, uint rev, out IntPtr sd, IntPtr size);
        [DllImport("advapi32.dll", SetLastError = true)] static extern bool SetKernelObjectSecurity(IntPtr h, uint info, IntPtr sd);
        [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr p);

        /// SYSTEM 进程默认不让管理员查看，主程序就核对不了管道对面是谁。
        /// 放开「管理员可查进程名」这一项（PROCESS_QUERY_LIMITED_INFORMATION），别的不给
        static void LetAdminsQueryMe()
        {
            IntPtr sd;
            if (!ConvertStringSecurityDescriptorToSecurityDescriptor("D:(A;;GA;;;SY)(A;;0x1000;;;BA)", 1, out sd, IntPtr.Zero)) { Log.W("建权限描述失败 " + Marshal.GetLastWin32Error()); return; }
            try { if (!SetKernelObjectSecurity(Native.GetCurrentProcess(), 4, sd)) Log.W("改进程权限失败 " + Marshal.GetLastWin32Error()); }
            finally { LocalFree(sd); }
        }

        public static int Injector()
        {
            LetAdminsQueryMe();
            SecureInput.StartInInjector();
            Thread t = new Thread(delegate () { InjectorLoop(); });
            t.SetApartmentState(ApartmentState.MTA); t.Start(); t.Join();
            return 0;
        }

        static void InjectorLoop()
        {
            Log.I("注入小助手开始，会话 " + Process.GetCurrentProcess().SessionId);
            PipeSecurity ps = new PipeSecurity();
            ps.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null), PipeAccessRights.FullControl, AccessControlType.Allow));
            ps.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null), PipeAccessRights.ReadWrite, AccessControlType.Allow));
            INPUT[] tmp = new INPUT[1]; int size = Marshal.SizeOf(typeof(INPUT));
            while (true)
            {
                try
                {
                    using (NamedPipeServerStream srv = new NamedPipeServerStream(Inject.PipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.None, 4096, 4096, ps))
                    {
                        srv.WaitForConnection();
                        while (true)
                        {
                            INPUT[] inputs = Inject.Decode(srv);
                            if (inputs == null) break;
                            FollowInputDesktop();
                            // 控制记录：要不要吞安全桌面上的键鼠、把光标放哪（主程序在锁屏桌面上放不了光标）
                            List<INPUT> real = null;
                            for (int k = 0; k < inputs.Length; k++)
                            {
                                if (inputs[k].type != Inject.TYPE_CONTROL) { if (real != null) real.Add(inputs[k]); continue; }
                                if (real == null) { real = new List<INPUT>(); for (int j = 0; j < k; j++) real.Add(inputs[j]); }
                                SecureInput.Swallow = inputs[k].u.mi.mouseData != 0;
                                if ((inputs[k].u.mi.dwFlags & 1) != 0) Native.SetCursorPos(inputs[k].u.mi.dx, inputs[k].u.mi.dy);
                            }
                            if (real != null) { inputs = real.ToArray(); if (inputs.Length == 0) continue; }
                            uint n = Native.SendInput((uint)inputs.Length, inputs, size);
                            if (n != inputs.Length) { curDeskName = ""; FollowInputDesktop(); Native.SendInput((uint)inputs.Length, inputs, size); }
                        }
                    }
                }
                catch (Exception e) { Log.W("注入管道出错：" + e.Message); Thread.Sleep(500); }
            }
        }
    }
}
