// 加密：身份密钥、ECDH、HKDF、加密帧（协议第 2、3 节）
using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;

namespace DuoInput
{
    public static class Hex
    {
        public static string Of(byte[] b) { StringBuilder sb = new StringBuilder(b.Length * 2); foreach (byte x in b) sb.Append(x.ToString("x2")); return sb.ToString(); }
        public static byte[] Parse(string s) { byte[] r = new byte[s.Length / 2]; for (int i = 0; i < r.Length; i++) r[i] = Convert.ToByte(s.Substring(i * 2, 2), 16); return r; }
    }

    public static class Bytes
    {
        public static byte[] Concat(params byte[][] parts) { int n = 0; foreach (byte[] p in parts) n += p.Length; byte[] r = new byte[n]; int o = 0; foreach (byte[] p in parts) { Buffer.BlockCopy(p, 0, r, o, p.Length); o += p.Length; } return r; }
        public static byte[] Slice(byte[] b, int off, int len) { byte[] r = new byte[len]; Buffer.BlockCopy(b, off, r, 0, len); return r; }
        public static bool ConstEq(byte[] a, byte[] b) { if (a.Length != b.Length) return false; int d = 0; for (int i = 0; i < a.Length; i++) d |= a[i] ^ b[i]; return d == 0; }
        public static void PutU32(byte[] b, int o, uint v) { b[o] = (byte)(v >> 24); b[o + 1] = (byte)(v >> 16); b[o + 2] = (byte)(v >> 8); b[o + 3] = (byte)v; }
        public static void PutU64(byte[] b, int o, ulong v) { for (int i = 7; i >= 0; i--) { b[o + i] = (byte)v; v >>= 8; } }
        public static uint U32(byte[] b, int o) { return ((uint)b[o] << 24) | ((uint)b[o + 1] << 16) | ((uint)b[o + 2] << 8) | b[o + 3]; }
        public static ulong U64(byte[] b, int o) { ulong v = 0; for (int i = 0; i < 8; i++) v = (v << 8) | b[o + i]; return v; }
        public static byte[] Ascii(string s) { return Encoding.ASCII.GetBytes(s); }
    }

    public static class Crypto
    {
        static readonly RandomNumberGenerator Rng = RandomNumberGenerator.Create();
        public static byte[] Random(int n) { byte[] b = new byte[n]; lock (Rng) Rng.GetBytes(b); return b; }
        public static byte[] Sha256(byte[] d) { using (SHA256 h = SHA256.Create()) return h.ComputeHash(d); }
        public static byte[] Hmac(byte[] key, byte[] data) { using (HMACSHA256 h = new HMACSHA256(key)) return h.ComputeHash(data); }

        public static byte[] HkdfExpand(byte[] prk, byte[] info, int len)
        {
            byte[] okm = new byte[len]; byte[] t = new byte[0]; int pos = 0; byte n = 1;
            while (pos < len)
            {
                t = Hmac(prk, Bytes.Concat(t, info, new byte[] { n }));
                int c = Math.Min(t.Length, len - pos); Buffer.BlockCopy(t, 0, okm, pos, c); pos += c; n++;
            }
            return okm;
        }

        public static ECParameters PubParams(byte[] xy)
        {
            ECParameters p = new ECParameters(); p.Curve = ECCurve.NamedCurves.nistP256;
            ECPoint q = new ECPoint(); q.X = Bytes.Slice(xy, 0, 32); q.Y = Bytes.Slice(xy, 32, 32); p.Q = q; return p;
        }

        public static byte[] PubOf(ECParameters p) { return Bytes.Concat(p.Q.X, p.Q.Y); }

        /// S = SHA256(Z)
        public static byte[] SharedHash(ECDiffieHellmanCng mine, byte[] peerXY)
        {
            using (ECDiffieHellmanCng peer = new ECDiffieHellmanCng())
            {
                peer.ImportParameters(PubParams(peerXY));
                return mine.DeriveKeyFromHash(peer.PublicKey, HashAlgorithmName.SHA256);
            }
        }

        public static ECDiffieHellmanCng NewEphemeral()
        {
            ECDiffieHellmanCng e = new ECDiffieHellmanCng(ECCurve.NamedCurves.nistP256);
            return e;
        }

        public static byte[] EphPub(ECDiffieHellmanCng e) { return PubOf(e.ExportParameters(false)); }

        public static bool Verify(byte[] pubXY, byte[] data, byte[] sig)
        {
            try
            {
                using (ECDsaCng v = new ECDsaCng())
                {
                    v.ImportParameters(PubParams(pubXY));
                    return v.VerifyData(data, sig, HashAlgorithmName.SHA256);
                }
            }
            catch { return false; }
        }

        public static string PairCode(byte[] T)
        {
            byte[] h = Sha256(Bytes.Concat(Bytes.Ascii("SharedKM pair"), T));
            return (Bytes.U32(h, 0) % 1000000).ToString("D6");
        }
    }

    /// 长期身份：ECDSA P-256，DPAPI 加密存在 %APPDATA%\DuoInput\identity.bin
    public sealed class Identity
    {
        public ECDsaCng Key; public byte[] Pub;

        public static Identity LoadOrCreate(string path)
        {
            Identity id = new Identity();
            if (File.Exists(path))
            {
                byte[] raw = ProtectedData.Unprotect(File.ReadAllBytes(path), Bytes.Ascii("SharedKM-id"), DataProtectionScope.CurrentUser);
                ECParameters p = Crypto.PubParams(Bytes.Slice(raw, 32, 64)); p.D = Bytes.Slice(raw, 0, 32);
                id.Key = new ECDsaCng(); id.Key.ImportParameters(p);
            }
            else
            {
                id.Key = new ECDsaCng(ECCurve.NamedCurves.nistP256);
                ECParameters p = id.Key.ExportParameters(true);
                byte[] raw = Bytes.Concat(p.D, p.Q.X, p.Q.Y);
                Directory.CreateDirectory(Path.GetDirectoryName(path));
                File.WriteAllBytes(path, ProtectedData.Protect(raw, Bytes.Ascii("SharedKM-id"), DataProtectionScope.CurrentUser));
            }
            id.Pub = Crypto.PubOf(id.Key.ExportParameters(false));
            return id;
        }

        public byte[] Sign(byte[] data) { lock (Key) return Key.SignData(data, HashAlgorithmName.SHA256); }
    }

    /// 一个方向的加密/解密状态
    public sealed class FrameCipher
    {
        readonly byte[] enc, mac; ulong seq;
        public FrameCipher(byte[] encKey, byte[] macKey) { enc = encKey; mac = macKey; }

        /// 返回完整帧（含 4 字节长度）
        public byte[] Seal(byte[] plain) { return Seal(plain, Crypto.Random(16)); }

        public byte[] Seal(byte[] plain, byte[] iv)
        {
            byte[] ct;
            using (Aes a = Aes.Create())
            {
                a.Mode = CipherMode.CBC; a.Padding = PaddingMode.PKCS7; a.Key = enc; a.IV = iv;
                using (ICryptoTransform t = a.CreateEncryptor()) ct = t.TransformFinalBlock(plain, 0, plain.Length);
            }
            byte[] s = new byte[8]; Bytes.PutU64(s, 0, seq); seq++;
            byte[] m = Crypto.Hmac(mac, Bytes.Concat(s, iv, ct));
            byte[] body = Bytes.Concat(s, iv, ct, m);
            byte[] len = new byte[4]; Bytes.PutU32(len, 0, (uint)body.Length);
            return Bytes.Concat(len, body);
        }

        /// body = 长度之后的全部字节
        public byte[] Open(byte[] body)
        {
            if (body.Length < 8 + 16 + 16 + 32) throw new IOException("帧太短");
            int ctLen = body.Length - 8 - 16 - 32;
            byte[] macGot = Bytes.Slice(body, body.Length - 32, 32);
            byte[] macExp = Crypto.Hmac(mac, Bytes.Slice(body, 0, body.Length - 32));
            if (!Bytes.ConstEq(macGot, macExp)) throw new IOException("校验失败");
            ulong s = Bytes.U64(body, 0);
            if (s != seq) throw new IOException("序号不对：" + s + " 期望 " + seq);
            seq++;
            using (Aes a = Aes.Create())
            {
                a.Mode = CipherMode.CBC; a.Padding = PaddingMode.PKCS7; a.Key = enc; a.IV = Bytes.Slice(body, 8, 16);
                using (ICryptoTransform t = a.CreateDecryptor()) return t.TransformFinalBlock(body, 24, ctLen);
            }
        }
    }

    public sealed class SessionKeys
    {
        public byte[] T, S, PRK, OKM;
        public byte[] EncI, MacI, EncR, MacR;
        public string Code;

        public static SessionKeys Derive(byte[] helloI, byte[] helloR, byte[] S)
        {
            SessionKeys k = new SessionKeys();
            k.T = Crypto.Sha256(Bytes.Concat(helloI, helloR));
            k.S = S;
            k.PRK = Crypto.Hmac(k.T, S);
            k.OKM = Crypto.HkdfExpand(k.PRK, Bytes.Ascii("SharedKM v1 session keys"), 128);
            k.EncI = Bytes.Slice(k.OKM, 0, 32); k.MacI = Bytes.Slice(k.OKM, 32, 32);
            k.EncR = Bytes.Slice(k.OKM, 64, 32); k.MacR = Bytes.Slice(k.OKM, 96, 32);
            k.Code = Crypto.PairCode(k.T);
            return k;
        }
    }

    public static class SelfTest
    {
        public static string Run(string vectorsPath)
        {
            StringBuilder o = new StringBuilder();
            var js = new System.Web.Script.Serialization.JavaScriptSerializer();
            var root = (System.Collections.Generic.Dictionary<string, object>)js.DeserializeObject(File.ReadAllText(vectorsPath, Encoding.UTF8));
            var inp = (System.Collections.Generic.Dictionary<string, object>)root["input"];
            Func<string, byte[]> H = delegate (string k) { return Hex.Parse((string)inp[k]); };

            ECParameters pi = Crypto.PubParams(H("pubI")); pi.D = H("privI");
            ECParameters pr = Crypto.PubParams(H("pubR")); pr.D = H("privR");
            using (ECDiffieHellmanCng eI = new ECDiffieHellmanCng())
            using (ECDiffieHellmanCng eR = new ECDiffieHellmanCng())
            {
                eI.ImportParameters(pi); eR.ImportParameters(pr);
                o.AppendLine("pubI " + Hex.Of(Crypto.EphPub(eI)));
                o.AppendLine("pubR " + Hex.Of(Crypto.EphPub(eR)));
                byte[] S1 = Crypto.SharedHash(eI, H("pubR"));
                byte[] S2 = Crypto.SharedHash(eR, H("pubI"));
                o.AppendLine("S " + Hex.Of(S1) + (Bytes.ConstEq(S1, S2) ? "" : "  !! 两边不一致"));
                byte[] helloI = Encoding.UTF8.GetBytes((string)inp["helloI_utf8"]);
                byte[] helloR = Encoding.UTF8.GetBytes((string)inp["helloR_utf8"]);
                SessionKeys k = SessionKeys.Derive(helloI, helloR, S1);
                o.AppendLine("T " + Hex.Of(k.T));
                o.AppendLine("PRK " + Hex.Of(k.PRK));
                o.AppendLine("OKM " + Hex.Of(k.OKM));
                o.AppendLine("encI " + Hex.Of(k.EncI));
                o.AppendLine("macI " + Hex.Of(k.MacI));
                o.AppendLine("encR " + Hex.Of(k.EncR));
                o.AppendLine("macR " + Hex.Of(k.MacR));
                o.AppendLine("code " + k.Code);
                FrameCipher fc = new FrameCipher(k.EncI, k.MacI);
                byte[] frame = fc.Seal(H("frame_plaintext"), H("iv"));
                o.AppendLine("frame " + Hex.Of(frame));
                FrameCipher fo = new FrameCipher(k.EncI, k.MacI);
                byte[] back = fo.Open(Bytes.Slice(frame, 4, frame.Length - 4));
                o.AppendLine("frame_open " + Hex.Of(back));
            }
            using (ECDsaCng sk = new ECDsaCng(ECCurve.NamedCurves.nistP256))
            {
                byte[] msg = Bytes.Ascii("SharedKM selftest");
                byte[] sig = sk.SignData(msg, HashAlgorithmName.SHA256);
                byte[] pub = Crypto.PubOf(sk.ExportParameters(false));
                o.AppendLine("sig_len " + sig.Length + " verify " + Crypto.Verify(pub, msg, sig));
                o.AppendLine("sample_pub " + Hex.Of(pub));
                o.AppendLine("sample_sig " + Hex.Of(sig));
            }
            return o.ToString();
        }
    }
}
