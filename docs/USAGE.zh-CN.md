# DuoInput 使用说明（Windows + Mac 共用一套键盘鼠标）

## 一、装好之后怎么用
1. 两台开机登录后，DuoInput 自己在后台运行：
   - 笔记本：右下角托盘里一个圆形图标（灰 = 没连上，橙 = 等配对，绿 = 已连上，蓝 = 正在控制 Mac，紫 = Mac 正在控制笔记本）。鼠标停在上面能看到网络和延迟。
   - Mac：右上角菜单栏「● 键鼠」（灰 = 没连上，绿 = 已连上，蓝 = 远控中，红 = 缺权限），后面跟延迟毫秒数。
2. **第一次配对**：两边各弹一个 6 位数字，一样就两边都点「一样，配对」。以后不再问。
3. **从笔记本控制 Mac**：用笔记本的触控板/鼠标把光标往**右**推出屏幕边缘，光标就出现在 Mac 屏幕左边；这时笔记本键盘打的字、按的快捷键都进 Mac（Ctrl+C 自动变成 ⌘C）。往左推回来就回到笔记本。
4. **从 Mac 控制笔记本**：直接用 Mac 的触控板/键盘，把光标往**左**推出 Mac 屏幕边缘。
5. **复制粘贴**：在一边复制文字、截图、文件或文件夹，到另一边直接粘贴。文件会在光标来到那台电脑时开始传，传完就能粘贴（大文件托盘/菜单栏会显示进度）。
6. **拖文件过去**：按住文件拖到朝向对方的屏幕边上（笔记本是最右边，Mac 是最左边），**等那条蓝色细条出来**，在蓝条上松手，文件就发到对方的「下载」文件夹。拖着东西时光标**不会**跨过去（故意的，防止拖窗口拖到另一台），松手的位置就是蓝条。
   - 笔记本上的蓝条由一个普通身份的小进程（`DuoInput.exe --drop-helper`）负责：主程序是管理员身份，Windows 不让资源管理器把文件拖给管理员窗口。
7. **卡住了**：按 **Ctrl+Alt+Shift+Esc**（Mac 上 **⌃⌥⇧Esc**）立刻把键鼠拉回本机。
8. **热键切换**：Ctrl+Alt+Shift+空格 直接切过去 / 切回来。
9. **锁定两台**：托盘或菜单栏 →「锁定两台电脑」。
10. **锁屏时照样能用**：
    - 笔记本锁着：笔记本的鼠标照样能推进 Mac 用；推回来在锁屏界面输密码解锁。
    - Mac 锁着（或黑屏）：用笔记本键鼠推进 Mac，屏幕会自己亮，用笔记本键盘输 Mac 密码解锁。
    - 笔记本的输密码界面和 UAC 弹窗：由 SYSTEM 小助手接管，Mac 那边也能操作。
11. **Mac 截图（用笔记本键盘，光标在 Mac 上）**：开着「Ctrl/⌘ 互换」时，Ctrl+Shift+4 框选、Ctrl+Shift+3 全屏、Ctrl+Shift+5 工具栏，图存在 Mac 桌面；再加按 Win 键（如 Ctrl+Win+Shift+4）图进剪贴板，推回笔记本直接 Ctrl+V。
12. **设置**：托盘双击或右键 →「设置…」；Mac 菜单栏 →「设置…」。屏幕摆放（拖蓝色方块）、Ctrl/⌘ 互换、鼠标/滚轮速度和方向、四角防误碰、穿越要不要按住修饰键、剪贴板同步开关、文件大小上限、Mac 地址。

## 二、第一次安装
- **笔记本**：运行 `build\DeskLink.exe`，托盘右键 →「开机自启（装到本机）」，UAC 弹窗点「是」。它会：
  - 复制到 `C:\Program Files\DuoInput\`；
  - 建两个计划任务：`\DuoInput\DuoInput`（登录时以最高权限启动，能控制管理员窗口）和 `\DuoInput\DuoInput-System`（SYSTEM 小助手，让 Mac 能操作笔记本的锁屏和 UAC 弹窗）；
  - 把配置搬到 `C:\ProgramData\DuoInput\`（只有管理员能改）。
- **Mac**：`/Applications/DuoInput.app`。第一次运行到「系统设置 → 隐私与安全性 → 辅助功能」打开「共用键鼠」。菜单栏勾「开机自启」（远程也可以：`/Applications/DuoInput.app/Contents/MacOS/DuoInput --login-item on`，要在图形会话里跑，SSH 里用 `mac/gui-run.sh` 包一层）。
- **笔记本更新到新版**：编译后运行 `build\DeskLink.exe --install`，UAC 点「是」。它会停掉旧进程、换掉 `C:\Program Files\DuoInput\DuoInput.exe`、重新拉起。
- **笔记本装好后应该有 4 个 DuoInput 进程**：主程序（管理员）、SYSTEM 启动器（会话 0）、注入小助手（SYSTEM，会话 1）、拖放小进程（普通身份，`--drop-helper`）。主日志里能看到「已接上 SYSTEM 注入小助手」「已接上安全桌面键鼠通道」「拖放小窗口接上了」三行。

## 三、重新编译（不需要装任何东西）
- 笔记本：双击 `windows\build.cmd`（用系统自带的 C# 编译器），产物 `build\DeskLink.exe`。
- Mac：`cd ~/Projects/shared-mouse-keyboard/mac && ./build.sh --install`（用系统自带的 Swift，用固定开发者证书签名，重编译后权限不掉）。

## 四、文件在哪
| | 笔记本（安装版） | 笔记本（直接运行） | Mac |
|---|---|---|---|
| 设置/配对/身份 | `C:\ProgramData\DuoInput\` | `%APPDATA%\DuoInput\` | `~/Library/Application Support/DuoInput/` |
| 日志 | `C:\ProgramData\DuoInput\logs\` | `%LOCALAPPDATA%\DuoInput\logs\` | `~/Library/Logs/DuoInput/` |
| SYSTEM 小助手日志 | `C:\Program Files\DuoInput\logs\` | — | — |
| 剪贴板文件缓存（留最近 3 份） | `C:\ProgramData\DuoInput\clip\` | `%LOCALAPPDATA%\DuoInput\clip\` | `~/Library/Caches/DuoInput/clip/` |

## 五、常见问题
- **一直灰色连不上**：看两台是不是同一个 Wi-Fi；不在同一网络时会自动走 Tailscale（两台都要开着 Tailscale）。设置里的「Mac 的地址」第一个是局域网 IP，后面是 Tailscale IP。
- **Mac 上动不了 / 菜单栏红色**：辅助功能权限没开或失效，菜单栏 →「权限检查」。
- **Mac 输密码时笔记本打字没反应**：Mac 有「安全输入」（密码框）开着时会这样，菜单栏会提示。
- **想重新配对**：托盘 / 菜单栏 →「重新配对」→「是」，几秒后两边都弹 6 位码，一样就两边点「一样，配对」。
- **鼠标突然过不去**：先看主日志最后几行。日志里偶尔会有「钩子疑似被系统摘掉，重装」，这是程序在自己恢复，几秒内就好。还不行就按 Ctrl+Alt+Shift+Esc，或者托盘「退出」再从开始菜单/计划任务重新启动。
- **笔记本一锁就自己解开**：那是 Windows Hello 刷脸，跟 DuoInput 无关。
- **卸载**：托盘右键取消勾「开机自启」（会弹 UAC）。Mac 上把 DuoInput.app 拖进废纸篓。
- **调试口**（只给测试用，默认关）：127.0.0.1:24811，一行 JSON 命令。安装版只有管理员在 `C:\ProgramData\DuoInput\` 建了 `debug.enable` 才能开。
