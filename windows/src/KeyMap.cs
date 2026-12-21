// Windows 扫描码（含 E0 扩展）↔ USB HID usage（page 0x07 键盘 / 0x0C 媒体）
using System.Collections.Generic;

namespace DuoInput
{
    public static class KeyMap
    {
        public const uint KB = 0x070000, CONSUMER = 0x0C0000;
        // HID 修饰键 0xE0..0xE7：LCtrl LShift LAlt LGUI RCtrl RShift RAlt RGUI
        static readonly Dictionary<int, uint> ScanToHid = new Dictionary<int, uint>();
        static readonly Dictionary<uint, int> HidToScan = new Dictionary<uint, int>();
        static readonly Dictionary<int, uint> VkToConsumer = new Dictionary<int, uint>();
        static readonly Dictionary<uint, int> ConsumerToVk = new Dictionary<uint, int>();

        static void K(int scan, uint hid) { ScanToHid[scan] = KB | hid; if (!HidToScan.ContainsKey(KB | hid)) HidToScan[KB | hid] = scan; }
        static void C(int vk, uint usage) { VkToConsumer[vk] = CONSUMER | usage; ConsumerToVk[CONSUMER | usage] = vk; }

        static KeyMap()
        {
            K(0x01, 0x29); // Esc
            int[] digits = { 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B };
            for (int i = 0; i < 10; i++) K(digits[i], (uint)(0x1E + i)); // 1..9,0
            K(0x0C, 0x2D); K(0x0D, 0x2E); K(0x0E, 0x2A); K(0x0F, 0x2B);
            // 字母：按 HID a..z 顺序给出扫描码
            int[] letters = { 0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32, 0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C };
            for (int i = 0; i < 26; i++) K(letters[i], (uint)(0x04 + i));
            K(0x1A, 0x2F); K(0x1B, 0x30); K(0x1C, 0x28); K(0x1D, 0xE0);
            K(0x27, 0x33); K(0x28, 0x34); K(0x29, 0x35); K(0x2A, 0xE1); K(0x2B, 0x31);
            K(0x33, 0x36); K(0x34, 0x37); K(0x35, 0x38); K(0x36, 0xE5); K(0x37, 0x55);
            K(0x38, 0xE2); K(0x39, 0x2C); K(0x3A, 0x39);
            for (int i = 0; i < 10; i++) K(0x3B + i, (uint)(0x3A + i)); // F1..F10
            K(0x46, 0x47); // ScrollLock
            K(0x47, 0x5F); K(0x48, 0x60); K(0x49, 0x61); K(0x4A, 0x56); K(0x4B, 0x5C); K(0x4C, 0x5D); K(0x4D, 0x5E);
            K(0x4E, 0x57); K(0x4F, 0x59); K(0x50, 0x5A); K(0x51, 0x5B); K(0x52, 0x62); K(0x53, 0x63);
            K(0x56, 0x64); K(0x57, 0x44); K(0x58, 0x45); K(0x59, 0x67);
            int[] f13 = { 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6A, 0x6B, 0x6C, 0x6D, 0x6E };
            for (int i = 0; i < f13.Length; i++) K(f13[i], (uint)(0x68 + i)); // F13..F23
            K(0x76, 0x73); // F24
            K(0x70, 0x88); K(0x73, 0x87); K(0x79, 0x8A); K(0x7B, 0x8B); K(0x7D, 0x89); // 日文键
            K(0xF2, 0x90); K(0xF1, 0x91); // 韩文 Hangul / Hanja → LANG1/LANG2
            // E0 扩展
            K(0xE01C, 0x58); K(0xE01D, 0xE4); K(0xE035, 0x54); K(0xE037, 0x46); K(0xE038, 0xE6);
            K(0xE045, 0x53); // NumLock（钩子里 NumLock 带扩展位）
            K(0xE047, 0x4A); K(0xE048, 0x52); K(0xE049, 0x4B); K(0xE04B, 0x50); K(0xE04D, 0x4F);
            K(0xE04F, 0x4D); K(0xE050, 0x51); K(0xE051, 0x4E); K(0xE052, 0x49); K(0xE053, 0x4C);
            K(0xE05B, 0xE3); K(0xE05C, 0xE7); K(0xE05D, 0x65); K(0xE05E, 0x66);
            K(0x45, 0x48); // Pause（钩子里是 0x45 不带扩展）
            // 媒体键（按虚拟键码识别）
            C(0xAD, 0xE2); C(0xAE, 0xEA); C(0xAF, 0xE9); C(0xB0, 0xB5); C(0xB1, 0xB6); C(0xB2, 0xB7); C(0xB3, 0xCD);
        }

        /// 钩子事件 → HID；0 = 不认识
        public static uint FromHook(uint vk, uint scan, bool extended)
        {
            uint c;
            if (VkToConsumer.TryGetValue((int)vk, out c)) return c;
            if (vk == 0x13) return KB | 0x48;           // Pause
            if (vk == 0x90) return KB | 0x53;           // NumLock
            if (vk == 0x2C) return KB | 0x46;           // PrintScreen
            if (extended && (scan == 0x2A || scan == 0x36)) return 0;   // 「虚拟 Shift」（E0 2A），不是真按键
            int key = (int)scan | (extended ? 0xE000 : 0);
            if (ScanToHid.TryGetValue(key, out c)) return c;
            if (extended && ScanToHid.TryGetValue((int)scan, out c)) return c;
            return 0;
        }

        /// HID → 要注入的扫描码（含 E0 位）；媒体键返回 vk（isVk=true）
        public static bool ToInject(uint usage, out int code, out bool isVk)
        {
            isVk = false;
            int vk;
            if (ConsumerToVk.TryGetValue(usage, out vk)) { code = vk; isVk = true; return true; }
            if (usage == (KB | 0x48)) { code = 0x13; isVk = true; return true; }   // Pause 用 vk 注入
            if (usage == (KB | 0x46)) { code = 0x2C; isVk = true; return true; }   // PrintScreen 用 vk 注入
            return HidToScan.TryGetValue(usage, out code);
        }

        public static bool IsModifier(uint usage) { return usage >= (KB | 0xE0) && usage <= (KB | 0xE7); }
        public static uint ModBit(uint usage) { return 1u << (int)((usage & 0xFF) - 0xE0); }

        /// Ctrl↔Cmd 互换（Windows Ctrl = HID Ctrl，Mac ⌘ = HID GUI）
        public static uint Swap(uint usage, bool swap)
        {
            if (!swap) return usage;
            switch (usage & 0xFFFFFF)
            {
                case KB | 0xE0: return KB | 0xE3;
                case KB | 0xE3: return KB | 0xE0;
                case KB | 0xE4: return KB | 0xE7;
                case KB | 0xE7: return KB | 0xE4;
            }
            return usage;
        }
    }
}
