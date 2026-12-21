# DuoInput 协议 v1（两端必须逐字节遵守）

> 项目早期叫 SharedKM，线上的固定标签（握手魔数 `SKM1`、签名/派生密钥用的 `SharedKM auth` / `SharedKM pair` / `SharedKM v1 session keys`）保持原样，新旧版本互通。

所有整数 **大端**（network order）。f32 = IEEE754 单精度大端。字符串 = UTF-8。

## 0. 角色和端口
- TCP 24810。**Mac 监听，Windows 主动连**（Windows 不开端口、防火墙不弹；Mac 接受入站不需要本地网络授权）。
- 连接分两种通道：`main`（控制、键鼠、剪贴板通告）和 `file`（文件/大块数据）。都由 Windows 发起；file 通道在 main 进入 READY 后再开。
- 连接建立方叫 **I**（initiator），监听方叫 **R**（responder）。键鼠控制是**对等**的，跟 I/R 无关。
- Windows 连接地址顺序：已学到的局域网 IP → 300ms 后并行 Tailscale IP / 主机名 → 先握手成功的用；走 Tailscale 时每 60s 试一次局域网，**不在远控中**才切换。断线重连退避 0.5s→1s→2s→…→最长 5s。

## 1. 明文握手帧
`u32 len | payload`（len ≤ 65536）。payload 前 4 字节固定 ASCII `SKM1`，第 5 字节是步骤号：
1. I→R `COMMIT`：`SKM1 01` + 32B `SHA256(helloI)`
2. R→I `HELLO_R`：`SKM1 02` + helloR（JSON 字节）
3. I→R `HELLO_I`：`SKM1 03` + helloI（JSON 字节）；R 校验 SHA256 与 COMMIT 相等，否则断开。

hello JSON（字段齐全，顺序随意，两端拿到的是**原始字节**，计算时用原始字节不重新序列化）：
```json
{"v":1,"os":"windows|mac","name":"MY-PC","id":"<base64 64B>","eph":"<base64 64B>","nonce":"<base64 32B>","channel":"main|file","caps":["clip","files","drop","lock"]}
```
- `id` = 长期身份公钥（ECDSA P-256）X‖Y 共 64 字节；`eph` = 本次临时 ECDH P-256 公钥 X‖Y 64 字节。

## 2. 密钥派生
- `T = SHA256(helloI_bytes ‖ helloR_bytes)`
- `Z` = ECDH(P-256) 共享点 x 坐标（32B）；`S = SHA256(Z)`（.NET `DeriveKeyFromHash(pub, SHA256)` 无前后缀；Mac：`sharedSecret` 原始字节再 SHA256）
- `PRK = HMAC-SHA256(key = T, msg = S)`
- `OKM = HKDF-Expand(PRK, info = "SharedKM v1 session keys", L = 128)`：`T1 = HMAC(PRK, info‖0x01)`，`Tn = HMAC(PRK, T(n-1)‖info‖n)`
- `encI = OKM[0:32]  macI = OKM[32:64]`（I→R 方向）；`encR = OKM[64:96]  macR = OKM[96:128]`（R→I 方向）
- 配对码 `code = (u32(SHA256("SharedKM pair" ‖ T)[0:4]) mod 1000000)`，6 位补零。

## 3. 加密帧
`u32 len | u64 seq | 16B IV | ciphertext | 32B MAC`，len = 其后全部字节数，≤ 8 MiB。
- `MAC = HMAC-SHA256(macKey_dir, seq(8B) ‖ IV ‖ ciphertext)`，常量时间比较。
- ciphertext = AES-256-CBC(encKey_dir, IV, PKCS7(plaintext))。IV 每帧随机。
- seq 每个方向从 0 开始，每帧 +1，收到的不等于期望值 → 断开。
- plaintext = `u8 type | body`。

## 4. 握手后流程
1. 双方各发 `AUTH`（0x01）：body = 64B 签名（ECDSA P-256 + SHA-256，r‖s），被签数据 = ASCII `"SharedKM auth"` ‖ 角色字节（I 用 `'I'`，R 用 `'R'`）‖ T。收方用对方 hello 里的 `id` 验证。
2. AUTH 互验通过后，双方各发一次**信任状态** `PAIR`（0x02）body `u8`：`2` = 我已信任你，`3` = 我还不信任你（v1.1 起，12-21 审核后补，解决「只有一边信任」时卡死）。
   - 收到对方状态后：**两边都是 2** → 各发 `READY`（0x03）。
   - **只要有一边是 3** → 两边都弹窗显示配对码让用户核对（已信任的一方也要弹，用户需要两边的码对照）；用户点「一致」→ 发 `PAIR` body `u8 1`，点「不一致」→ `u8 0` 并断开。**本方已确认且收到对方 1** → 把对方 id/name/os 存进信任列表（已有则覆盖）→ 发 READY。120 秒没完成 → 断开，弹窗随之关闭。
   - 收到 READY 时如果自己还没发 READY，不断开，记下等自己这边流程走完。
   - file 通道不配对：双方都必须发 `2`，任何一方是 3 → 断开。
3. 双方都发过且收到 READY 后通道可用。READY 之前只允许 AUTH/PAIR/READY/PING/PONG。

## 5. 消息类型（加密帧内）
| type | 名字 | body | 说明 |
|---|---|---|---|
| 0x01 | AUTH | sig[64] | |
| 0x02 | PAIR | u8 accept | |
| 0x03 | READY | 空 | |
| 0x04 | PING | u64 t_ms | 每 500ms 双向各发一次 |
| 0x05 | PONG | u64 t_ms（原样回） | 算往返延迟 |
| 0x06 | CONFIG | JSON | 见第 6 节 |
| 0x10 | ENTER | f32 pos, u32 mods | 控制方→被控方：光标从你的「朝向我那条边」进入，位置 pos（0..1，沿边从上/左量起）；mods = 当时按着的修饰键（HID 位图，bit0..7 = 0xE0..0xE7） |
| 0x11 | LEAVE | 空 | 控制方收回控制（热键/救命键/断线前），被控方松开所有键和鼠标键 |
| 0x12 | RETURN | f32 pos | 被控方→控制方：光标被推出了我朝向你的那条边，位置 pos；被控方同时松开所有键 |
| 0x13 | TAKEOVER | 空 | 被控方→控制方：本机有人在摸真实键鼠，我收回；控制方立刻退出远控 |
| 0x20 | MOVE | f32 dx, f32 dy | 逻辑像素（Windows=物理像素÷缩放；Mac=点），已乘发送方速度设置之前的原值；接收方乘自己的速度倍率 |
| 0x21 | BUTTON | u8 btn, u8 down | btn 1左 2右 3中 4后退 5前进 |
| 0x22 | WHEEL | i32 dy, i32 dx, u8 flags | 120 = 一格；dy>0 = 滚轮向前（内容向下看上面）；dx>0 = 向右；flags bit0 = 连续（触控板像素级，1 像素 = 12 单位） |
| 0x30 | KEY | u32 usage, u8 down, u8 repeat | usage = (HID page<<16)\|id；page 0x07 键盘，0x0C 媒体；repeat=1 表示系统自动连发 |
| 0x31 | KEYSYNC | u8 n, u32 usage[n] | 控制方随 PING 发「我这边现在按着的键」，被控方松开不在列表里的（只松不按） |
| 0x40 | CLIP | JSON | 剪贴板通告，见第 7 节 |
| 0x50 | LOCK | 空 | 锁定本机屏幕 |
| 0x51 | NOTICE | UTF-8 文本 | 在对方弹通知 |
| 0x60 | FILE_GET | u8 idLen, id, u32 index, u64 offset | file 通道：请第 index 项从 offset 开始 |
| 0x61 | FILE_CHUNK | u8 idLen, id, u32 index, u64 offset, data | 每块 ≤ 256 KiB |
| 0x62 | FILE_END | u8 idLen, id, u32 index, u64 size | 这一项发完 |
| 0x63 | FILE_ERR | u8 idLen, id, u32 index, UTF-8 msg | |
| 0x64 | FILE_CANCEL | u8 idLen, id | 收方不要这个通告的数据了（v1.1）：提供方停止该 id 的所有发送，不回 END |

**文件通道并发规则（v1.1，12-21 联调后补）**：
- 提供方：每个 FILE_GET 各自处理（可并发），块交错发在同一条 file 通道上；收到 FILE_CANCEL 立刻停该 id。
- 收方：按 (id, index) 把 CHUNK/END/ERR 分给对应的拉取任务，不认识的直接丢。文字/图片的拉取不能排在大文件后面（单独并发）。
- 剪贴板来了**新的**通告时，之前还没拉完的剪贴板拉取（text/image/files）一律取消：发 FILE_CANCEL、删 .part。drop（拖文件）不取消。
- 提供方发现源文件读不到/变短了 → FILE_ERR。
- **给键鼠让路**（12-21 联调实测：大文件把慢 Wi-Fi 塞满时键鼠延迟从 10ms 涨到 226ms）：file 通道发送缓冲 128KB；提供方本机在跨屏状态（远控/被控）时，>1MB 的项块大小改 64KB、每块至少停 30ms，并按 main 通道 RTT 调整停顿（RTT>40ms 停顿翻倍+10，最多 400ms；否则减半）。不跨屏时全速。

修饰键映射（`swapCtrlCmd`，默认开）在**发送方**做：发往 Mac 时 E0↔E3、E4↔E7；Mac 发往 Windows 时同样 E3↔E0、E7↔E4。

## 6. CONFIG（JSON）
```json
{"rev":1734768000000,"peerSide":"right","swapCtrlCmd":true,"addrs":["192.168.1.20"],"name":"my-mac"}
```
- `peerSide` = 从**发送方**看，对方在哪边（left/right/top/bottom）。收方的 peerSide 取反。
- `rev` = 布局最后修改时间（毫秒）；双方都在 READY 后发一次，rev 大的为准，相同以 I 为准；之后任一边改设置再发。
- `addrs` = 发送方当前局域网 IPv4（Mac 发给 Windows，供 Windows 记住）。

## 7. 剪贴板 CLIP（JSON）
```json
{"id":"<uuid>","kind":"text|image|files|drop","text":"…","items":[{"i":0,"path":"a/b.txt","size":123,"dir":false}],"total":123}
```
- `id` 只能是 `[0-9A-Za-z-]`、1–64 个字符；收方不符合就整条丢弃（防路径穿越）。`path` 每段不能是 `.`/`..`、不能含盘符或开头的 `/`；收方拼出最终路径后必须仍在目标目录内。
- 整条 CLIP JSON 超过 4 MiB（文件太多）→ 发送方不发，本机提示。
- 文本 ≤ 256 KiB：直接放 `text`，`items` 空。
- 大文本 → items 一项 `clipboard.txt`；图片 → items 一项 `clipboard.png`（PNG）；文件/文件夹 → 展开成相对路径列表（空文件夹 dir=true，size=0）。
- 文本、图片：收方**立刻**拉取并写进剪贴板。文件：收方在**自己变成光标所在的那台**时（收到 ENTER，或自己收回本地控制）才拉，拉完写进剪贴板。`drop`：立刻拉到「下载」文件夹并在文件管理器里选中。
- 拉取在 file 通道上：顺序发 FILE_GET，收 CHUNK…END；断线重连后从已收大小续传（临时文件 `.part`）。
- 自己写剪贴板引起的变化不再回发（各端自己防回环）。

## 8. 防卡键规则（两端都做）
- 控制方进入远控时：把本机正按着的键在本机补发抬起；ENTER 带上修饰键状态，被控方按下这些修饰键。
- 被控方：记录自己注入过且没抬起的键/鼠标键；收到 LEAVE、发出 RETURN/TAKEOVER、心跳超时（1.5s）、断线、锁屏时全部抬起。
- 控制方：心跳超时/断线 → 立刻退出远控，光标回到本机边缘。
- KEYSYNC 兜底。

## 9. 本机调试口（只在开了调试开关时）
127.0.0.1:24811，一行一个 JSON 命令，回一行 JSON。仅测试用，默认关闭。
