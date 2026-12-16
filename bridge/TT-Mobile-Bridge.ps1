param(
  [int]$Port = 47890,
  [switch]$NoTray
)

$ErrorActionPreference = 'Stop'
$baseDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$toolsDir = Join-Path $baseDir 'tools'
$fwDir = Join-Path $baseDir 'Firmware'
$workDir = Join-Path $baseDir 'work'
New-Item -ItemType Directory -Force -Path $toolsDir | Out-Null
New-Item -ItemType Directory -Force -Path $fwDir | Out-Null
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

$csharpSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.IO.Ports;
using System.Management;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using System.Xml;
using Microsoft.Win32;

namespace TTMobileBridge
{
    public class ToolPaths
    {
        public string adbPath;
        public string fastbootPath;
        public string odin4Path;
        public string odin3Path;
        public string iosIdPath;
        public string iosInfoPath;
        public string iosPairPath;
        public string iosBackupPath;
    }

    public class SubStream : Stream
    {
        private readonly Stream _inner;
        private readonly long _offset;
        private readonly long _length;
        private long _pos;

        public SubStream(Stream inner, long offset, long length)
        {
            if (inner == null) throw new ArgumentNullException("inner");
            if (offset < 0 || length < 0) throw new ArgumentOutOfRangeException("offset");
            _inner = inner;
            _offset = offset;
            _length = length;
            _pos = 0;
        }

        public override bool CanRead { get { return true; } }
        public override bool CanSeek { get { return _inner.CanSeek; } }
        public override bool CanWrite { get { return false; } }
        public override long Length { get { return _length; } }

        public override long Position
        {
            get { return _pos; }
            set { Seek(value, SeekOrigin.Begin); }
        }

        public override void Flush() { }

        public override int Read(byte[] buffer, int offset, int count)
        {
            if (_pos >= _length || count <= 0) return 0;
            long rem = _length - _pos;
            int toRead = (int)Math.Min((long)count, rem);
            _inner.Position = _offset + _pos;
            int n = _inner.Read(buffer, offset, toRead);
            _pos += n;
            return n;
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            long target = _pos;
            if (origin == SeekOrigin.Begin) target = offset;
            else if (origin == SeekOrigin.Current) target = _pos + offset;
            else if (origin == SeekOrigin.End) target = _length + offset;
            if (target < 0) target = 0;
            if (target > _length) target = _length;
            _pos = target;
            return _pos;
        }

        public override void SetLength(long value) { throw new NotSupportedException(); }
        public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    }

    public class TarEntryInfo
    {
        public string Name;
        public string BaseName;
        public string CleanName;
        public bool IsLz4;
        public long DataOffset;
        public long RawSize;
        public string TarPath;
    }

    public static class TarArchiveScanner
    {
        private static string ReadAsciiZ(byte[] buf, int offset, int len)
        {
            int end = offset;
            int max = Math.Min(buf.Length, offset + len);
            while (end < max && buf[end] != 0) end++;
            if (end <= offset) return "";
            return Encoding.UTF8.GetString(buf, offset, end - offset).Trim();
        }

        private static long ParseTarNumber(byte[] hdr, int offset, int len)
        {
            if (offset + len > hdr.Length) return 0;
            if ((hdr[offset] & 0x80) != 0)
            {
                ulong val = (ulong)(hdr[offset] & 0x7F);
                for (int i = 1; i < len; i++)
                {
                    val = (val << 8) | hdr[offset + i];
                }
                return (long)val;
            }
            string s = ReadAsciiZ(hdr, offset, len).Trim();
            if (string.IsNullOrEmpty(s)) return 0;
            return Convert.ToInt64(s, 8);
        }

        private static bool IsAllZero(byte[] buf, int len)
        {
            for (int i = 0; i < len; i++)
            {
                if (buf[i] != 0) return false;
            }
            return true;
        }

        private static bool VerifyChecksum(byte[] hdr)
        {
            long stored;
            try
            {
                string s = ReadAsciiZ(hdr, 148, 8).Trim();
                if (string.IsNullOrEmpty(s)) return false;
                stored = Convert.ToInt64(s, 8);
            }
            catch { return false; }

            long sum = 0;
            for (int i = 0; i < 512; i++)
            {
                if (i >= 148 && i < 156) sum += 32;
                else sum += hdr[i];
            }
            return sum == stored;
        }

        private static int ReadExactOrEof(Stream s, byte[] buf, int count)
        {
            int total = 0;
            while (total < count)
            {
                int n = s.Read(buf, total, count - total);
                if (n <= 0) break;
                total += n;
            }
            return total;
        }

        public static List<TarEntryInfo> Scan(Stream tarStream, string tarPath)
        {
            if (tarStream == null) throw new ArgumentNullException("tarStream");
            List<TarEntryInfo> result = new List<TarEntryInfo>();
            tarStream.Seek(0, SeekOrigin.Begin);
            byte[] hdr = new byte[512];
            string pendingLongName = null;

            while (true)
            {
                int got = ReadExactOrEof(tarStream, hdr, 512);
                if (got < 512) break;
                if (IsAllZero(hdr, 512)) break;
                if (!VerifyChecksum(hdr)) break;

                char typeFlag = (char)hdr[156];
                if (typeFlag == '\0') typeFlag = '0';
                long rawSize = ParseTarNumber(hdr, 124, 12);
                if (rawSize < 0) break;

                long dataOffset = tarStream.Position;
                long paddedSize = (rawSize + 511L) & ~511L;

                if (typeFlag == 'L')
                {
                    if (rawSize > 0 && rawSize <= 65536)
                    {
                        byte[] nameBytes = new byte[(int)rawSize];
                        int nr = ReadExactOrEof(tarStream, nameBytes, (int)rawSize);
                        pendingLongName = Encoding.UTF8.GetString(nameBytes, 0, nr).TrimEnd('\0', '\r', '\n');
                    }
                    tarStream.Seek(dataOffset + paddedSize, SeekOrigin.Begin);
                    continue;
                }

                if (typeFlag == '0')
                {
                    string name = pendingLongName;
                    pendingLongName = null;
                    if (string.IsNullOrEmpty(name))
                    {
                        name = ReadAsciiZ(hdr, 0, 100);
                        string magic = ReadAsciiZ(hdr, 257, 5);
                        if (magic.StartsWith("ustar", StringComparison.Ordinal))
                        {
                            string prefix = ReadAsciiZ(hdr, 345, 155);
                            if (!string.IsNullOrEmpty(prefix))
                            {
                                name = prefix.TrimEnd('/') + "/" + name;
                            }
                        }
                    }

                    string normalized = (name ?? "").Replace('\\', '/');
                    string baseName = Path.GetFileName(normalized);
                    bool inMetaDir = normalized.StartsWith("meta-data/", StringComparison.OrdinalIgnoreCase);
                    if (!inMetaDir && !string.IsNullOrEmpty(baseName) && !baseName.StartsWith("._", StringComparison.Ordinal))
                    {
                        bool isLz4 = baseName.EndsWith(".lz4", StringComparison.OrdinalIgnoreCase);
                        string clean = isLz4 ? baseName.Substring(0, baseName.Length - 4) : baseName;
                        TarEntryInfo item = new TarEntryInfo();
                        item.Name = normalized;
                        item.BaseName = baseName;
                        item.CleanName = clean;
                        item.IsLz4 = isLz4;
                        item.DataOffset = dataOffset;
                        item.RawSize = rawSize;
                        item.TarPath = tarPath ?? "";
                        result.Add(item);
                    }
                }
                else
                {
                    pendingLongName = null;
                }

                tarStream.Seek(dataOffset + paddedSize, SeekOrigin.Begin);
            }

            return result;
        }
    }

    public class Lz4FrameStream : Stream
    {
        private readonly Stream _raw;
        private bool _inFrame = false;
        private bool _eof = false;
        private bool _blockIndep = true;
        private bool _hasBlockChecksum = false;
        private bool _hasContentChecksum = false;
        private int _maxBlockSize = 4194304;
        private byte[] _compBuf;
        private byte[] _outBuf;
        private int _outLen = 0;
        private int _outPos = 0;
        private byte[] _prevTail = new byte[65536];
        private int _prevTailLen = 0;

        public Lz4FrameStream(Stream raw)
        {
            if (raw == null) throw new ArgumentNullException("raw");
            _raw = raw;
        }

        public override bool CanRead { get { return true; } }
        public override bool CanSeek { get { return false; } }
        public override bool CanWrite { get { return false; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position
        {
            get { throw new NotSupportedException(); }
            set { throw new NotSupportedException(); }
        }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
        public override void SetLength(long value) { throw new NotSupportedException(); }
        public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }

        private static bool TryReadExact(Stream s, byte[] buf, int count)
        {
            int tot = 0;
            while (tot < count)
            {
                int n = s.Read(buf, tot, count - tot);
                if (n <= 0) break;
                tot += n;
            }
            if (tot == 0) return false;
            if (tot < count) throw new EndOfStreamException("Unexpected EOF inside LZ4 frame");
            return true;
        }

        private static void ReadExactBytes(Stream s, byte[] buf, int count)
        {
            if (!TryReadExact(s, buf, count)) throw new EndOfStreamException("Unexpected EOF inside LZ4 frame");
        }

        private static uint ReadUInt32LE(byte[] b, int off)
        {
            return (uint)(b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24));
        }

        private static long ReadInt64LE(byte[] b, int off)
        {
            uint lo = ReadUInt32LE(b, off);
            uint hi = ReadUInt32LE(b, off + 4);
            return ((long)hi << 32) | (long)lo;
        }

        private static void SkipStreamBytes(Stream s, long count)
        {
            if (count <= 0) return;
            if (s.CanSeek)
            {
                s.Seek(count, SeekOrigin.Current);
                return;
            }
            byte[] tmp = new byte[8192];
            long rem = count;
            while (rem > 0)
            {
                int toRead = (int)Math.Min(tmp.Length, rem);
                int n = s.Read(tmp, 0, toRead);
                if (n <= 0) throw new EndOfStreamException("Unexpected EOF skipping LZ4 bytes");
                rem -= n;
            }
        }

        private static int BlockIdToMaxSize(int bd)
        {
            int id = (bd >> 4) & 0x07;
            if (id == 4) return 65536;
            if (id == 5) return 262144;
            if (id == 6) return 1048576;
            if (id == 7) return 4194304;
            throw new InvalidDataException("Unsupported LZ4 block max size id: " + id);
        }

        private bool StartNextFrame()
        {
            byte[] b4 = new byte[4];
            byte[] b2 = new byte[2];
            byte[] b8 = new byte[8];
            byte[] b1 = new byte[1];

            while (true)
            {
                if (!TryReadExact(_raw, b4, 4))
                {
                    _eof = true;
                    _inFrame = false;
                    return false;
                }
                uint magic = ReadUInt32LE(b4, 0);
                if (magic >= 0x184D2A50U && magic <= 0x184D2A5FU)
                {
                    ReadExactBytes(_raw, b4, 4);
                    uint skipLen = ReadUInt32LE(b4, 0);
                    SkipStreamBytes(_raw, (long)skipLen);
                    continue;
                }
                if (magic != 0x184D2204U)
                {
                    throw new InvalidDataException(string.Format("Invalid LZ4 frame magic: 0x{0:X8}", magic));
                }

                ReadExactBytes(_raw, b2, 2);
                byte flg = b2[0];
                byte bd = b2[1];
                if ((flg & 0xC0) != 0x40) throw new InvalidDataException("Unsupported LZ4 frame version");

                _blockIndep = (flg & 0x20) != 0;
                _hasBlockChecksum = (flg & 0x10) != 0;
                bool hasContentSize = (flg & 0x08) != 0;
                _hasContentChecksum = (flg & 0x04) != 0;
                bool hasDictId = (flg & 0x01) != 0;

                _maxBlockSize = BlockIdToMaxSize(bd);
                if (_outBuf == null || _outBuf.Length < _maxBlockSize) _outBuf = new byte[_maxBlockSize];
                if (_compBuf == null || _compBuf.Length < _maxBlockSize) _compBuf = new byte[_maxBlockSize];

                if (hasContentSize) ReadExactBytes(_raw, b8, 8);
                if (hasDictId) ReadExactBytes(_raw, b4, 4);
                ReadExactBytes(_raw, b1, 1); // Header checksum

                _prevTailLen = 0;
                _inFrame = true;
                return true;
            }
        }

        private void DecodeLz4Block(byte[] src, int srcLen, byte[] dst, out int dstLen)
        {
            int sp = 0;
            int dp = 0;
            while (sp < srcLen)
            {
                int token = src[sp++];
                int litLen = (token >> 4) & 0x0F;
                if (litLen == 15)
                {
                    while (true)
                    {
                        if (sp >= srcLen) throw new InvalidDataException("Truncated LZ4 literal length");
                        int add = src[sp++];
                        litLen += add;
                        if (add != 255) break;
                    }
                }
                if (sp + litLen > srcLen) throw new InvalidDataException("Truncated LZ4 literals");
                if (dp + litLen > dst.Length) throw new InvalidDataException("LZ4 literal overflow");
                if (litLen > 0)
                {
                    Buffer.BlockCopy(src, sp, dst, dp, litLen);
                    sp += litLen;
                    dp += litLen;
                }
                if (sp >= srcLen) break;

                if (sp + 2 > srcLen) throw new InvalidDataException("Truncated LZ4 match offset");
                int matchOffset = src[sp] | (src[sp + 1] << 8);
                sp += 2;
                if (matchOffset == 0) throw new InvalidDataException("Invalid zero LZ4 match offset");

                int matchLen = (token & 0x0F) + 4;
                if ((token & 0x0F) == 15)
                {
                    while (true)
                    {
                        if (sp >= srcLen) throw new InvalidDataException("Truncated LZ4 match length");
                        int add = src[sp++];
                        matchLen += add;
                        if (add != 255) break;
                    }
                }
                if (dp + matchLen > dst.Length) throw new InvalidDataException("LZ4 match overflow");

                for (int k = 0; k < matchLen; k++)
                {
                    int rel = dp - matchOffset;
                    if (rel >= 0)
                    {
                        dst[dp] = dst[rel];
                    }
                    else
                    {
                        if (_blockIndep) throw new InvalidDataException("LZ4 invalid independent backreference");
                        int histIdx = _prevTailLen + rel;
                        if (histIdx < 0 || histIdx >= _prevTailLen) throw new InvalidDataException("LZ4 backreference out of history");
                        dst[dp] = _prevTail[histIdx];
                    }
                    dp++;
                }
            }
            dstLen = dp;
        }

        private void AppendToPrevTail(byte[] block, int len)
        {
            if (len <= 0) return;
            if (len >= 65536)
            {
                Buffer.BlockCopy(block, len - 65536, _prevTail, 0, 65536);
                _prevTailLen = 65536;
                return;
            }
            int keep = Math.Min(_prevTailLen, 65536 - len);
            if (keep > 0 && _prevTailLen > keep)
            {
                Buffer.BlockCopy(_prevTail, _prevTailLen - keep, _prevTail, 0, keep);
            }
            Buffer.BlockCopy(block, 0, _prevTail, keep, len);
            _prevTailLen = keep + len;
        }

        private bool ReadNextBlock()
        {
            byte[] b4 = new byte[4];
            while (true)
            {
                if (_eof) return false;
                if (!_inFrame)
                {
                    if (!StartNextFrame()) return false;
                }

                ReadExactBytes(_raw, b4, 4);
                uint blockHdr = ReadUInt32LE(b4, 0);
                if (blockHdr == 0)
                {
                    if (_hasContentChecksum) SkipStreamBytes(_raw, 4);
                    _inFrame = false;
                    continue;
                }

                bool isUncompressed = (blockHdr & 0x80000000U) != 0;
                int blockSize = (int)(blockHdr & 0x7FFFFFFFU);
                if (blockSize < 0 || blockSize > _maxBlockSize)
                {
                    throw new InvalidDataException("LZ4 block exceeds max block size: " + blockSize);
                }

                if (blockSize > 0) ReadExactBytes(_raw, _compBuf, blockSize);
                if (_hasBlockChecksum) SkipStreamBytes(_raw, 4);

                if (isUncompressed)
                {
                    if (blockSize > 0) Buffer.BlockCopy(_compBuf, 0, _outBuf, 0, blockSize);
                    _outLen = blockSize;
                }
                else
                {
                    DecodeLz4Block(_compBuf, blockSize, _outBuf, out _outLen);
                }
                if (!_blockIndep) AppendToPrevTail(_outBuf, _outLen);

                _outPos = 0;
                if (_outLen > 0) return true;
            }
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            if (count <= 0) return 0;
            int totalCopied = 0;
            while (totalCopied < count)
            {
                if (_outPos >= _outLen)
                {
                    if (!ReadNextBlock()) break;
                }
                int avail = _outLen - _outPos;
                int take = Math.Min(avail, count - totalCopied);
                Buffer.BlockCopy(_outBuf, _outPos, buffer, offset + totalCopied, take);
                _outPos += take;
                totalCopied += take;
            }
            return totalCopied;
        }

        public static long GetUncompressedLength(Stream rawStream)
        {
            return GetUncompressedLength(rawStream, null, null);
        }

        public static long GetUncompressedLength(Stream rawStream, Func<bool> isAborted, Action<long> onRawProgress)
        {
            if (rawStream == null) throw new ArgumentNullException("rawStream");
            long origPos = rawStream.CanSeek ? rawStream.Position : 0;
            try
            {
                if (rawStream.CanSeek)
                {
                    byte[] b4 = new byte[4];
                    byte[] b2 = new byte[2];
                    byte[] b8 = new byte[8];
                    byte[] b1 = new byte[1];
                    long totalFast = 0;
                    bool fastValid = true;

                    while (TryReadExact(rawStream, b4, 4))
                    {
                        if (isAborted != null && isAborted()) throw new OperationCanceledException("Da huy kiem tra LZ4.");
                        uint magic = ReadUInt32LE(b4, 0);
                        if (magic >= 0x184D2A50U && magic <= 0x184D2A5FU)
                        {
                            ReadExactBytes(rawStream, b4, 4);
                            SkipStreamBytes(rawStream, (long)ReadUInt32LE(b4, 0));
                            continue;
                        }
                        if (magic != 0x184D2204U) { fastValid = false; break; }

                        ReadExactBytes(rawStream, b2, 2);
                        byte flg = b2[0];
                        if ((flg & 0xC0) != 0x40) { fastValid = false; break; }
                        bool hasBlkChk = (flg & 0x10) != 0;
                        bool hasCntSize = (flg & 0x08) != 0;
                        bool hasCntChk = (flg & 0x04) != 0;
                        bool hasDict = (flg & 0x01) != 0;

                        if (!hasCntSize) { fastValid = false; break; }
                        ReadExactBytes(rawStream, b8, 8);
                        long frameSize = ReadInt64LE(b8, 0);
                        if (frameSize <= 0) { fastValid = false; break; }
                        if (hasDict) ReadExactBytes(rawStream, b4, 4);
                        ReadExactBytes(rawStream, b1, 1);

                        while (true)
                        {
                            ReadExactBytes(rawStream, b4, 4);
                            uint bh = ReadUInt32LE(b4, 0);
                            if (bh == 0)
                            {
                                if (hasCntChk) SkipStreamBytes(rawStream, 4);
                                break;
                            }
                            long skipBlk = (long)(bh & 0x7FFFFFFFU) + (hasBlkChk ? 4L : 0L);
                            rawStream.Seek(skipBlk, SeekOrigin.Current);
                        }
                        totalFast += frameSize;
                    }
                    if (fastValid && totalFast > 0) return totalFast;
                    rawStream.Seek(origPos, SeekOrigin.Begin);
                }

                long counted = 0;
                byte[] scratch = new byte[65536];
                DateTime lastProg = DateTime.MinValue;
                using (Lz4FrameStream dec = new Lz4FrameStream(rawStream))
                {
                    int n;
                    while ((n = dec.Read(scratch, 0, scratch.Length)) > 0)
                    {
                        if (isAborted != null && isAborted()) throw new OperationCanceledException("Da huy kiem tra LZ4.");
                        counted += n;
                        if (onRawProgress != null)
                        {
                            DateTime now = DateTime.UtcNow;
                            if ((now - lastProg).TotalMilliseconds >= 150)
                            {
                                lastProg = now;
                                try { onRawProgress(rawStream.CanSeek ? (rawStream.Position - origPos) : counted); } catch { }
                            }
                        }
                    }
                }
                return counted;
            }
            finally
            {
                if (rawStream.CanSeek) rawStream.Seek(origPos, SeekOrigin.Begin);
            }
        }
    }

    public class PitEntry
    {
        public int BinaryType;
        public int DeviceType;
        public int PartitionId;
        public int Attributes;
        public int UpdateAttributes;
        public int BlockSizeOrOffset;
        public int BlockCount;
        public int FileOffset;
        public int FileSize;
        public string PartitionName;
        public string FlashFilename;
        public string FotaFilename;
    }

    public class PitData
    {
        public int EntryCount;
        public List<PitEntry> Entries = new List<PitEntry>();
    }

    public static class PitParser
    {
        private static string ReadAsciiZ(byte[] buf, int offset, int maxLen)
        {
            int end = offset;
            int limit = Math.Min(buf.Length, offset + maxLen);
            while (end < limit && buf[end] != 0) end++;
            return end > offset ? Encoding.ASCII.GetString(buf, offset, end - offset).Trim() : "";
        }

        public static PitData Parse(byte[] data)
        {
            if (data == null || data.Length < 28) throw new InvalidDataException("PIT buffer qua nho.");
            uint magic = BitConverter.ToUInt32(data, 0);
            if (magic != 0x12349876U) throw new InvalidDataException(string.Format("PIT magic khong hop le: 0x{0:X8}", magic));
            int count = BitConverter.ToInt32(data, 4);
            if (count <= 0 || count > 512) throw new InvalidDataException("So entry PIT khong hop le: " + count);
            if (data.Length < 28 + count * 132) throw new InvalidDataException("Du lieu PIT bi cat cut.");

            PitData pit = new PitData();
            pit.EntryCount = count;
            for (int i = 0; i < count; i++)
            {
                int off = 28 + i * 132;
                PitEntry e = new PitEntry();
                e.BinaryType = BitConverter.ToInt32(data, off + 0);
                e.DeviceType = BitConverter.ToInt32(data, off + 4);
                e.PartitionId = BitConverter.ToInt32(data, off + 8);
                e.Attributes = BitConverter.ToInt32(data, off + 12);
                e.UpdateAttributes = BitConverter.ToInt32(data, off + 16);
                e.BlockSizeOrOffset = BitConverter.ToInt32(data, off + 20);
                e.BlockCount = BitConverter.ToInt32(data, off + 24);
                e.FileOffset = BitConverter.ToInt32(data, off + 28);
                e.FileSize = BitConverter.ToInt32(data, off + 32);
                e.PartitionName = ReadAsciiZ(data, off + 36, 32);
                e.FlashFilename = ReadAsciiZ(data, off + 68, 32);
                e.FotaFilename = ReadAsciiZ(data, off + 100, 32);
                pit.Entries.Add(e);
            }
            return pit;
        }
    }

    public interface IOdinTransport : IDisposable
    {
        void Write(byte[] data, int offset, int count, int timeoutMs);
        void ReadExact(byte[] buffer, int offset, int count, int timeoutMs);
    }

    public class SerialOdinTransport : IOdinTransport
    {
        private SerialPort _sp;

        public SerialOdinTransport(string comPort)
        {
            if (string.IsNullOrEmpty(comPort)) throw new ArgumentNullException("comPort");
            _sp = new SerialPort(comPort, 115200, Parity.None, 8, StopBits.One);
            _sp.Handshake = Handshake.RequestToSend;
            _sp.DtrEnable = false;
            _sp.RtsEnable = false;
            _sp.ReadBufferSize = 1048576;
            _sp.WriteBufferSize = 1048576;
            _sp.ReadTimeout = 10000;
            _sp.WriteTimeout = 10000;
            _sp.Open();
            Thread.Sleep(50);
            try { _sp.DiscardInBuffer(); } catch { }
            try { _sp.DiscardOutBuffer(); } catch { }
        }

        public void Write(byte[] data, int offset, int count, int timeoutMs)
        {
            _sp.WriteTimeout = timeoutMs;
            int sent = 0;
            while (sent < count)
            {
                int slice = Math.Min(65536, count - sent);
                _sp.Write(data, offset + sent, slice);
                sent += slice;
            }
        }

        public void ReadExact(byte[] buffer, int offset, int count, int timeoutMs)
        {
            _sp.ReadTimeout = timeoutMs;
            int readTotal = 0;
            DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
            while (readTotal < count)
            {
                try
                {
                    int n = _sp.Read(buffer, offset + readTotal, count - readTotal);
                    if (n <= 0) throw new EndOfStreamException("COM port dong bat ngo khi doc Odin response.");
                    readTotal += n;
                }
                catch (TimeoutException)
                {
                    if (DateTime.UtcNow >= deadline)
                    {
                        throw new TimeoutException(string.Format("Het thoi gian cho phan hoi Odin ({0}/{1} bytes).", readTotal, count));
                    }
                }
            }
        }

        public void Dispose()
        {
            if (_sp != null)
            {
                try { if (_sp.IsOpen) _sp.Close(); } catch { }
                try { _sp.Dispose(); } catch { }
                _sp = null;
            }
        }
    }

    public class OdinLokeClient
    {
        private readonly IOdinTransport _tp;
        private readonly Action<string> _log;
        public short ProtocolVersion { get; private set; }
        public int FlashPacketSize { get; private set; }
        public int FlashSequenceMaxParts { get; private set; }
        public int FlashTimeoutMs { get; private set; }

        public OdinLokeClient(IOdinTransport transport, Action<string> logger)
        {
            if (transport == null) throw new ArgumentNullException("transport");
            _tp = transport;
            _log = logger;
            FlashPacketSize = 131072;
            FlashSequenceMaxParts = 240;
            FlashTimeoutMs = 30000;
        }

        private void Log(string msg)
        {
            if (_log != null) _log(msg);
        }

        private static void WriteInt32LE(byte[] buf, int off, int val)
        {
            buf[off + 0] = (byte)(val & 0xFF);
            buf[off + 1] = (byte)((val >> 8) & 0xFF);
            buf[off + 2] = (byte)((val >> 16) & 0xFF);
            buf[off + 3] = (byte)((val >> 24) & 0xFF);
        }

        private static void WriteInt64LE(byte[] buf, int off, long val)
        {
            WriteInt32LE(buf, off, (int)(val & 0xFFFFFFFFL));
            WriteInt32LE(buf, off + 4, (int)((val >> 32) & 0xFFFFFFFFL));
        }

        private static int ReadInt32LE(byte[] buf, int off)
        {
            return buf[off] | (buf[off + 1] << 8) | (buf[off + 2] << 16) | (buf[off + 3] << 24);
        }

        private byte[] SendCmdExpect(byte[] pkt1024, int expectedType, string stageName, int timeoutMs)
        {
            _tp.Write(pkt1024, 0, pkt1024.Length, timeoutMs);
            byte[] resp = new byte[8];
            _tp.ReadExact(resp, 0, 8, timeoutMs);
            int code = ReadInt32LE(resp, 0);
            int val = ReadInt32LE(resp, 4);
            if (code == -1 || val < 0)
            {
                throw new InvalidOperationException(string.Format("Bootloader Samsung tu choi o buoc {0} (code=0x{1:X}, status={2}). Kiem tra Binary Bit / cap USB!", stageName, code, val));
            }
            if (code != expectedType)
            {
                throw new InvalidDataException(string.Format("Phan hoi Odin khong khop o {0}: mong doi 0x{1:X2} nhung nhan 0x{2:X2}.", stageName, expectedType, code));
            }
            return resp;
        }

        public void Handshake()
        {
            byte[] hello = Encoding.ASCII.GetBytes("ODIN");
            _tp.Write(hello, 0, 4, 8000);
            byte[] ack = new byte[4];
            _tp.ReadExact(ack, 0, 4, 8000);
            string s = Encoding.ASCII.GetString(ack);
            if (s != "LOKE")
            {
                throw new InvalidDataException("Bat tay Odin that bai: nhan '" + s + "' thay vi 'LOKE'.");
            }
            Log("Odin/Loke: Handshake ODIN -> LOKE OK.");
        }

        public void BeginSession()
        {
            byte[] pkt = new byte[1024];
            WriteInt32LE(pkt, 0, 0x64);
            WriteInt32LE(pkt, 4, 0x00);
            WriteInt32LE(pkt, 8, int.MaxValue);
            byte[] resp = SendCmdExpect(pkt, 0x64, "BeginSession", 10000);
            ProtocolVersion = (short)(resp[6] | (resp[7] << 8));
            if (ProtocolVersion >= 2)
            {
                FlashTimeoutMs = 120000;
                FlashPacketSize = 1048576;
                FlashSequenceMaxParts = 30;
                byte[] fps = new byte[1024];
                WriteInt32LE(fps, 0, 0x64);
                WriteInt32LE(fps, 4, 0x05);
                WriteInt32LE(fps, 8, FlashPacketSize);
                byte[] r2 = SendCmdExpect(fps, 0x64, "FilePartSize", 10000);
                int ackVal = ReadInt32LE(r2, 4);
                if (ackVal != 0) throw new InvalidOperationException("Thiet lap FilePartSize that bai: status=" + ackVal);
            }
            else
            {
                FlashTimeoutMs = 30000;
                FlashPacketSize = 131072;
                FlashSequenceMaxParts = 240;
            }
            Log(string.Format("Odin/Loke: Phien ban giao thuc v{0}, goi {1} KB.", ProtocolVersion, FlashPacketSize / 1024));
        }

        public void SetTotalBytes(long totalBytes)
        {
            byte[] pkt = new byte[1024];
            WriteInt32LE(pkt, 0, 0x64);
            WriteInt32LE(pkt, 4, 0x02);
            WriteInt64LE(pkt, 8, totalBytes);
            SendCmdExpect(pkt, 0x64, "SetTotalBytes", 10000);
        }

        public PitData DumpPit()
        {
            byte[] reqStart = new byte[1024];
            WriteInt32LE(reqStart, 0, 0x65);
            WriteInt32LE(reqStart, 4, 0x01);
            byte[] rStart = SendCmdExpect(reqStart, 0x65, "DumpPitStart", 10000);
            int pitSize = ReadInt32LE(rStart, 4);
            if (pitSize <= 28 || pitSize > 16 * 1024 * 1024)
            {
                throw new InvalidDataException("Kich thuoc PIT khong hop le: " + pitSize);
            }

            byte[] pitBuf = new byte[pitSize];
            int blocks = (pitSize + 499) / 500;
            byte[] reqPart = new byte[1024];
            for (int i = 0; i < blocks; i++)
            {
                Array.Clear(reqPart, 0, reqPart.Length);
                WriteInt32LE(reqPart, 0, 0x65);
                WriteInt32LE(reqPart, 4, 0x02);
                WriteInt32LE(reqPart, 8, i);
                _tp.Write(reqPart, 0, 1024, 10000);
                int chunk = Math.Min(500, pitSize - i * 500);
                _tp.ReadExact(pitBuf, i * 500, chunk, 10000);
            }

            byte[] reqEnd = new byte[1024];
            WriteInt32LE(reqEnd, 0, 0x65);
            WriteInt32LE(reqEnd, 4, 0x03);
            SendCmdExpect(reqEnd, 0x65, "DumpPitEnd", 10000);

            PitData pit = PitParser.Parse(pitBuf);
            Log("Odin/Loke: Da doc PIT thanh cong (" + pit.EntryCount + " phan vung).");
            return pit;
        }

        private static void ReadPartBuffer(Stream s, byte[] buf, int count)
        {
            Array.Clear(buf, 0, count);
            int off = 0;
            while (off < count)
            {
                int n = s.Read(buf, off, count - off);
                if (n <= 0) break;
                off += n;
            }
        }

        public bool FlashPartition(Stream dataStream, long fileLength, PitEntry pit, Func<bool> isAborted, Action<long, long> onProgress)
        {
            if (dataStream == null) throw new ArgumentNullException("dataStream");
            if (pit == null) throw new ArgumentNullException("pit");
            if (fileLength < 0) throw new ArgumentOutOfRangeException("fileLength");

            byte[] reqFlash = new byte[1024];
            WriteInt32LE(reqFlash, 0, 0x66);
            WriteInt32LE(reqFlash, 4, 0x00);
            SendCmdExpect(reqFlash, 0x66, "RequestFlash(" + pit.PartitionName + ")", 15000);

            long seqMax = (long)FlashPacketSize * (long)FlashSequenceMaxParts;
            int sequences = fileLength == 0 ? 1 : (int)((fileLength + seqMax - 1L) / seqMax);
            long remaining = fileLength;
            long sentTotal = 0;
            byte[] partBuf = new byte[FlashPacketSize];
            byte[] ctrl = new byte[1024];

            for (int seqIdx = 0; seqIdx < sequences; seqIdx++)
            {
                if (isAborted != null && isAborted()) return false;
                bool isLast = (seqIdx == sequences - 1);
                int realSeqBytes = (int)Math.Min(seqMax, remaining);
                int parts = realSeqBytes == 0 ? 1 : ((realSeqBytes + FlashPacketSize - 1) / FlashPacketSize);
                int alignedSeqBytes = parts * FlashPacketSize;

                Array.Clear(ctrl, 0, ctrl.Length);
                WriteInt32LE(ctrl, 0, 0x66);
                WriteInt32LE(ctrl, 4, 0x02);
                WriteInt32LE(ctrl, 8, alignedSeqBytes);
                SendCmdExpect(ctrl, 0x66, "BeginSequence(" + pit.PartitionName + ")", 15000);

                for (int j = 0; j < parts; j++)
                {
                    if (isAborted != null && isAborted()) return false;
                    ReadPartBuffer(dataStream, partBuf, FlashPacketSize);
                    _tp.Write(partBuf, 0, FlashPacketSize, FlashTimeoutMs);

                    byte[] partResp = new byte[8];
                    _tp.ReadExact(partResp, 0, 8, FlashTimeoutMs);
                    int rCode = ReadInt32LE(partResp, 0);
                    int rIdx = ReadInt32LE(partResp, 4);
                    if (rCode != 0 || rIdx != j)
                    {
                        throw new InvalidOperationException(string.Format("Loi ghi block {0} tren {1} (code=0x{2:X}, rxIdx={3}).", j, pit.PartitionName, rCode, rIdx));
                    }

                    long adv = Math.Min((long)FlashPacketSize, fileLength - sentTotal);
                    if (adv > 0) sentTotal += adv;
                    if (onProgress != null) onProgress(sentTotal, fileLength);
                }

                Array.Clear(ctrl, 0, ctrl.Length);
                WriteInt32LE(ctrl, 0, 0x66);
                WriteInt32LE(ctrl, 4, 0x03);
                if (pit.BinaryType == 1)
                {
                    WriteInt32LE(ctrl, 8, 0x01);
                    WriteInt32LE(ctrl, 12, realSeqBytes);
                    WriteInt32LE(ctrl, 16, pit.BinaryType);
                    WriteInt32LE(ctrl, 20, pit.DeviceType);
                    WriteInt32LE(ctrl, 24, isLast ? 1 : 0);
                }
                else
                {
                    WriteInt32LE(ctrl, 8, 0x00);
                    WriteInt32LE(ctrl, 12, realSeqBytes);
                    WriteInt32LE(ctrl, 16, pit.BinaryType);
                    WriteInt32LE(ctrl, 20, pit.DeviceType);
                    WriteInt32LE(ctrl, 24, pit.PartitionId);
                    WriteInt32LE(ctrl, 28, isLast ? 1 : 0);
                    WriteInt32LE(ctrl, 32, 0);
                    WriteInt32LE(ctrl, 36, 0);
                }
                SendCmdExpect(ctrl, 0x66, "EndSequence(" + pit.PartitionName + ")", FlashTimeoutMs);
                remaining -= realSeqBytes;
            }
            return true;
        }

        public void EndSession(bool reboot)
        {
            byte[] endPkt = new byte[1024];
            WriteInt32LE(endPkt, 0, 0x67);
            WriteInt32LE(endPkt, 4, 0x00);
            SendCmdExpect(endPkt, 0x67, "EndSession", 10000);

            if (reboot)
            {
                byte[] rebPkt = new byte[1024];
                WriteInt32LE(rebPkt, 0, 0x67);
                WriteInt32LE(rebPkt, 4, 0x01);
                _tp.Write(rebPkt, 0, rebPkt.Length, 5000);
                try
                {
                    byte[] resp = new byte[8];
                    _tp.ReadExact(resp, 0, 8, 3000);
                    Log("Odin/Loke: Da gui lenh khoi dong lai may.");
                }
                catch (Exception)
                {
                    Log("Odin/Loke: Thiet bi da ngat cong USB de khoi dong lai ngay sau lenh Reboot (OK).");
                }
            }
        }
    }

    public class NativeFlashWorkItem
    {
        public string SlotName;
        public int PartIdx;
        public string TarPath;
        public TarEntryInfo Entry;
        public PitEntry Pit;
        public long UncompressedSize;
    }

    public class FlashJobState
    {
        public bool running = false;
        public bool done = false;
        public bool pass = false;
        public bool aborted = false;
        public string error = "";
        public string model = "";
        public string build = "";
        public string dataMode = "";
        public int stageIdx = -1;
        public int partIdx = -1;
        public int pct = 0;
        public double pctExact = 0;
        public string speed = "0 MB/s";
        public string stageMsg = "San sang";
        public string detail = "";
        public long bytesDone = 0;
        public long bytesTotal = 0;
        public double subPct = 0;
        public long startedAtMs = 0;
        public long finishedAtMs = 0;
        public long updatedAtMs = 0;
        public List<string> logs = new List<string>();
        public Process activeProc = null;
        public string workSubDir = "";
    }

    public class DownloadJobState
    {
        public bool running = false;
        public bool done = false;
        public bool ok = false;
        public bool aborted = false;
        public string error = "";
        public string stage = "San sang";
        public int pct = 0;
        public double pctExact = 0;
        public long downloadedBytes = 0;
        public long totalBytes = 0;
        public string speed = "0 MB/s";
        public string fileName = "";
        public string targetPath = "";
        public string fallbackUrl = "";
        public long updatedAtMs = 0;
        public HttpWebRequest activeReq = null;
    }

    public class BackupJobState
    {
        public bool running = false;
        public bool done = false;
        public bool ok = false;
        public bool aborted = false;
        public string mode = "backup";
        public string platform = "";
        public string backupId = "";
        public string targetDir = "";
        public string deviceName = "";
        public string model = "";
        public string serial = "";
        public string stageMsg = "San sang";
        public string detail = "";
        public string error = "";
        public int pct = 0;
        public double pctExact = 0;
        public long bytesDone = 0;
        public long bytesTotal = 0;
        public string speed = "0 MB/s";
        public int filesDone = 0;
        public int filesTotal = 0;
        public long startedAtMs = 0;
        public long finishedAtMs = 0;
        public long updatedAtMs = 0;
        public List<string> logs = new List<string>();
        public Process activeProc = null;
        public Dictionary<string, object> meta = null;
    }

    public static class SamsungFusCrypto
    {
        private static readonly int[] SHIFT = new[] { 0, 5, 10, 15, 4, 9, 14, 3, 8, 13, 2, 7, 12, 1, 6, 11 };

        private static int ReadInt32LE(byte[] b, int off)
        {
            return b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);
        }

        public static string AuthenticateNonce(byte[] authData, string nonce16)
        {
            if (authData == null || authData.Length < 100) throw new InvalidDataException("Thieu du lieu auth_param.dat.");
            string n16 = string.IsNullOrEmpty(nonce16) ? "0000000000000000" : (nonce16.Length >= 16 ? nonce16.Substring(0, 16) : nonce16.PadRight(16, '0'));
            byte[] inBlock = Encoding.ASCII.GetBytes(n16);
            int b1Size = ReadInt32LE(authData, 12);
            int b2Size = ReadInt32LE(authData, 20);
            int b3Size = ReadInt32LE(authData, 44);
            int headerOffset = 56;
            int[] tempBlock = new int[320];
            for (int i = 0; i < 16; i++) tempBlock[i] = inBlock[i];
            byte[] outBlock = new byte[16];
            int[] v15 = new int[64];
            int baseFinal = b1Size;
            int finalSrcStart = 288;

            for (int j = 0; j < 9; j++)
            {
                int srcStart = j * 32;
                int nextSrcStart = (j + 1) * 32;
                int blkIdBase = j * 16;
                int srcMid = srcStart + 16;
                for (int idx = 0; idx < 16; idx++) tempBlock[srcStart + 16 + idx] = tempBlock[srcStart + SHIFT[idx]];
                for (int i = 0; i < 4; i++)
                {
                    int i4 = i << 2;
                    int i16 = i << 4;
                    int blkIdRow = blkIdBase + i4;
                    long base262 = (long)baseFinal + b2Size + b3Size + (6144L * (i + ((long)j << 2)));
                    for (int k = 0; k < 4; k++)
                    {
                        int idxVal = tempBlock[srcMid + i4 + k];
                        int blkId = blkIdRow + k;
                        long base257 = ((long)blkId << 12) + ((long)idxVal << 4);
                        long selOffset = (long)baseFinal + b2Size + ((long)blkId << 5);
                        int outStart = i16 + (k << 2);
                        for (int outIdx = 0; outIdx < 4; outIdx++)
                        {
                            int acc = 0;
                            int selBase = outIdx << 3;
                            for (int bitIdx = 0; bitIdx < 8; bitIdx++)
                            {
                                int selByte = authData[headerOffset + selOffset + selBase + bitIdx];
                                int srcIdx = (selByte >> 3) & 0x1F;
                                int bitPos = 7 - (selByte & 0x7);
                                int srcByte = srcIdx < 16 ? authData[headerOffset + base257 + srcIdx] : 0;
                                acc |= ((srcByte >> bitPos) & 1) << (7 - bitIdx);
                            }
                            v15[outStart + outIdx] = acc & 0xFF;
                        }
                    }
                    for (int k2 = 0; k2 < 4; k2++)
                    {
                        int a1 = v15[i16 + k2], a2 = v15[i16 + k2 + 4], a3 = v15[i16 + k2 + 8], a4 = v15[i16 + k2 + 12];
                        long tblBase = headerOffset + base262 + 1536L * k2;
                        int hi1 = ((a1 & 0xF0) | (a2 >> 4)) & 0xFF, lo1 = (((a1 & 0x0F) << 4) | (a2 & 0x0F)) & 0xFF;
                        int v6 = ((16 * authData[tblBase + hi1]) ^ authData[tblBase + 256 + lo1]) & 0xFF;
                        int hi2 = ((a3 & 0xF0) | (a4 >> 4)) & 0xFF, lo2 = (((a3 & 0x0F) << 4) | (a4 & 0x0F)) & 0xFF;
                        int v7 = ((16 * authData[tblBase + 512 + hi2]) ^ authData[tblBase + 768 + lo2]) & 0xFF;
                        int hi3 = ((v6 & 0xF0) | (v7 >> 4)) & 0xFF, lo3 = (((v6 & 0x0F) << 4) | (v7 & 0x0F)) & 0xFF;
                        tempBlock[nextSrcStart + i4 + k2] = ((16 * authData[tblBase + 1024 + hi3]) ^ authData[tblBase + 1280 + lo3]) & 0xFF;
                    }
                }
            }

            for (int idx = 0; idx < 16; idx++)
            {
                long pos = headerOffset + (long)baseFinal + ((long)idx << 8) + tempBlock[SHIFT[idx] + finalSrcStart];
                outBlock[idx] = authData[pos];
            }
            return BitConverter.ToString(outBlock).Replace("-", "").ToLowerInvariant();
        }

        public static string GetLogicCheck(string inp, string nonce)
        {
            if (string.IsNullOrEmpty(inp) || string.IsNullOrEmpty(nonce)) return "";
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < nonce.Length; i++)
            {
                int idx = nonce[i] & 0x0F;
                if (idx < inp.Length) sb.Append(inp[idx]);
            }
            return sb.ToString();
        }

        public static byte[] ComputeDecryptionKey(string fileName, string model, string csc, string latestFwVer, string logicVal)
        {
            string keyStr = (!string.IsNullOrEmpty(fileName) && fileName.EndsWith(".enc4", StringComparison.OrdinalIgnoreCase))
                ? GetLogicCheck(latestFwVer, logicVal)
                : (csc + ":" + model + ":" + latestFwVer);
            using (MD5 md5 = MD5.Create())
            {
                return md5.ComputeHash(Encoding.ASCII.GetBytes(keyStr));
            }
        }
    }

    public static class FusStreamDecryptor
    {
        public static bool DecryptStream(Stream encIn, Stream plainOut, byte[] aesKey, long totalEncBytes, long startOffset, Func<bool> isAborted, Action<long> onChunkWritten)
        {
            if (encIn == null) throw new ArgumentNullException("encIn");
            if (plainOut == null) throw new ArgumentNullException("plainOut");
            if (aesKey == null || aesKey.Length != 16) throw new ArgumentException("aesKey must be 16 bytes");

            const int ChunkMax = 1048576;
            byte[] readBuf = new byte[ChunkMax + 16];
            byte[] decBuf = new byte[ChunkMax + 16];
            long processed = startOffset;
            int carry = 0;

            using (Aes aes = Aes.Create())
            {
                aes.Mode = CipherMode.ECB;
                aes.Padding = PaddingMode.None;
                aes.Key = aesKey;
                using (ICryptoTransform dec = aes.CreateDecryptor())
                {
                    while (true)
                    {
                        if (isAborted != null && isAborted()) return false;
                        long remRead = totalEncBytes - (processed + carry);
                        if (remRead <= 0) break;

                        int toAsk = (int)Math.Min((long)ChunkMax, remRead);
                        int n = encIn.Read(readBuf, carry, toAsk);
                        if (n <= 0)
                        {
                            throw new EndOfStreamException(string.Format("Luot tai FUS bi ngat o {0}/{1} bytes.", processed + carry, totalEncBytes));
                        }

                        int avail = carry + n;
                        int fullBlocksBytes = (avail / 16) * 16;
                        int newCarry = avail - fullBlocksBytes;

                        if (fullBlocksBytes > 0)
                        {
                            int decCount = dec.TransformBlock(readBuf, 0, fullBlocksBytes, decBuf, 0);
                            processed += decCount;
                            int writeLen = decCount;
                            if (processed == totalEncBytes && decCount >= 16)
                            {
                                int pad = decBuf[decCount - 1];
                                if (pad >= 1 && pad <= 16)
                                {
                                    bool okPad = true;
                                    for (int k = 1; k <= pad; k++)
                                    {
                                        if (decBuf[decCount - k] != pad) { okPad = false; break; }
                                    }
                                    if (okPad) writeLen -= pad;
                                }
                            }
                            if (writeLen > 0) plainOut.Write(decBuf, 0, writeLen);
                            if (onChunkWritten != null) onChunkWritten(processed);
                        }

                        if (newCarry > 0)
                        {
                            Buffer.BlockCopy(readBuf, fullBlocksBytes, readBuf, 0, newCarry);
                        }
                        carry = newCarry;
                    }
                }
            }

            if (carry != 0 || processed < totalEncBytes)
            {
                throw new EndOfStreamException(string.Format("File giai ma chua du dung luong ({0}/{1} bytes).", processed + carry, totalEncBytes));
            }
            return true;
        }
    }

    public static class FirmwareZipExtractor
    {
        public static string FormatSize(long bytes)
        {
            if (bytes < 0) bytes = 0;
            if (bytes >= 1073741824L) return string.Format(CultureInfo.InvariantCulture, "{0:0.##} GB", (double)bytes / 1073741824.0);
            if (bytes >= 1048576L) return string.Format(CultureInfo.InvariantCulture, "{0:0.#} MB", (double)bytes / 1048576.0);
            if (bytes >= 1024L) return string.Format(CultureInfo.InvariantCulture, "{0:0.#} KB", (double)bytes / 1024.0);
            return bytes + " B";
        }

        private static string FindPrefix(string dir, string prefix)
        {
            try
            {
                string[] files = Directory.GetFiles(dir, "*.tar*");
                for (int i = 0; i < files.Length; i++)
                {
                    if (Path.GetFileName(files[i]).StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                        return files[i];
                }
            }
            catch { }
            return null;
        }

        public static bool ExtractWithProgress(
            string zipPath,
            string targetDir,
            string dataMode,
            Func<bool> isAborted,
            Action<double, string, string, string, long, long, double> onProgress,
            Action<string> log)
        {
            if (string.IsNullOrEmpty(zipPath) || !File.Exists(zipPath)) throw new FileNotFoundException("Khong tim thay file ZIP.", zipPath);
            Directory.CreateDirectory(targetDir);

            FileInfo zfi = new FileInfo(zipPath);
            string normMode = (dataMode == "wipe") ? "wipe" : "keep";
            string stamp = zfi.Length.ToString(CultureInfo.InvariantCulture) + "|" + zfi.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture) + "|" + normMode;
            string okMarker = Path.Combine(targetDir, ".extract_ok");

            if (File.Exists(okMarker))
            {
                try
                {
                    string prevStamp = File.ReadAllText(okMarker, Encoding.UTF8).Trim();
                    bool hasAp = FindPrefix(targetDir, "AP_") != null;
                    bool hasChosenCsc = normMode == "wipe"
                        ? (FindPrefix(targetDir, "CSC_") != null)
                        : (FindPrefix(targetDir, "HOME_CSC_") != null);
                    if (prevStamp == stamp && hasAp && hasChosenCsc)
                    {
                        if (log != null) log("\u0110\u00e3 c\u00f3 s\u1eb5n c\u00e1c file gi\u1ea3i n\u00e9n h\u1ee3p l\u1ec7 trong " + targetDir);
                        if (onProgress != null) onProgress(32.0, "0 MB/s", "\u0110\u00e3 c\u00f3 s\u1eb5n c\u00e1c file gi\u1ea3i n\u00e9n \u2014 s\u1eb5n s\u00e0ng ki\u1ec3m tra...", "T\u00e1i s\u1eed d\u1ee5ng b\u1ed9 nh\u1edb \u0111\u1ec7m gi\u1ea3i n\u00e9n tr\u01b0\u1edbc \u0111\u00f3", zfi.Length, zfi.Length, 100.0);
                        return true;
                    }
                }
                catch { }
            }

            try { if (File.Exists(okMarker)) File.Delete(okMarker); } catch { }
            try
            {
                string[] staleParts = Directory.GetFiles(targetDir, "*.part");
                for (int i = 0; i < staleParts.Length; i++)
                {
                    try { File.Delete(staleParts[i]); } catch { }
                }
            }
            catch { }

            using (ZipArchive archive = ZipFile.OpenRead(zipPath))
            {
                List<ZipArchiveEntry> allFiles = new List<ZipArchiveEntry>();
                bool hasHomeCsc = false;
                bool hasNormalCsc = false;
                for (int i = 0; i < archive.Entries.Count; i++)
                {
                    ZipArchiveEntry e = archive.Entries[i];
                    if (string.IsNullOrEmpty(e.Name)) continue;
                    allFiles.Add(e);
                    if (e.Name.StartsWith("HOME_CSC_", StringComparison.OrdinalIgnoreCase)) hasHomeCsc = true;
                    else if (e.Name.StartsWith("CSC_", StringComparison.OrdinalIgnoreCase)) hasNormalCsc = true;
                }

                List<ZipArchiveEntry> selected = new List<ZipArchiveEntry>();
                for (int i = 0; i < allFiles.Count; i++)
                {
                    ZipArchiveEntry e = allFiles[i];
                    if (normMode != "wipe" && hasHomeCsc && e.Name.StartsWith("CSC_", StringComparison.OrdinalIgnoreCase))
                    {
                        if (log != null) log("B\u1ecf qua " + e.Name + " (\u0111ang ch\u1ecdn gi\u1eef d\u1eef li\u1ec7u HOME_CSC) \u0111\u1ec3 gi\u1ea3i n\u00e9n nhanh h\u01a1n.");
                        continue;
                    }
                    if (normMode == "wipe" && hasNormalCsc && e.Name.StartsWith("HOME_CSC_", StringComparison.OrdinalIgnoreCase))
                    {
                        if (log != null) log("B\u1ecf qua " + e.Name + " (\u0111ang ch\u1ecdn x\u00f3a s\u1ea1ch CSC) \u0111\u1ec3 gi\u1ea3i n\u00e9n nhanh h\u01a1n.");
                        continue;
                    }
                    selected.Add(e);
                }
                if (selected.Count == 0) selected = allFiles;

                long totalBytes = 0;
                for (int i = 0; i < selected.Count; i++) totalBytes += Math.Max(0L, selected[i].Length);
                if (totalBytes <= 0) totalBytes = 1;

                long doneBytes = 0;
                byte[] buf = new byte[1048576];
                Stopwatch totalSw = Stopwatch.StartNew();
                DateTime winStart = DateTime.UtcNow;
                long winBytes = 0;
                double lastMbps = 0;
                DateTime lastEmit = DateTime.MinValue;

                for (int ei = 0; ei < selected.Count; ei++)
                {
                    if (isAborted != null && isAborted()) return false;
                    ZipArchiveEntry ent = selected[ei];
                    string fileName = Path.GetFileName(ent.Name);
                    string destPath = Path.Combine(targetDir, fileName);
                    string partPath = destPath + ".part";
                    long entryDone = 0;
                    long entryLen = Math.Max(1L, ent.Length);

                    if (log != null)
                    {
                        log(string.Format("[Gi\u1ea3i n\u00e9n {0}/{1}] \u0110ang m\u1edf {2} ({3})...", ei + 1, selected.Count, fileName, FormatSize(ent.Length)));
                    }

                    if (onProgress != null)
                    {
                        double frac0 = Math.Min(1.0, (double)doneBytes / (double)totalBytes);
                        double pct0 = 5.0 + frac0 * 27.0;
                        double sub0 = frac0 * 100.0;
                        string spd0 = lastMbps > 0 ? string.Format(CultureInfo.InvariantCulture, "{0:0.#} MB/s", lastMbps) : "\u0110ang \u0111\u1ecdc...";
                        onProgress(
                            pct0,
                            spd0,
                            string.Format("\u0110ang gi\u1ea3i n\u00e9n ({0}/{1}): {2}", ei + 1, selected.Count, fileName),
                            string.Format("{0} / {1} ({2:0.#}% gi\u1ea3i n\u00e9n)", FormatSize(doneBytes), FormatSize(totalBytes), sub0),
                            doneBytes,
                            totalBytes,
                            sub0
                        );
                        lastEmit = DateTime.UtcNow;
                    }

                    bool completedEntry = false;
                    try
                    {
                        using (Stream zin = ent.Open())
                        using (FileStream zout = new FileStream(partPath, FileMode.Create, FileAccess.Write, FileShare.None, 1048576))
                        {
                            int n;
                            while ((n = zin.Read(buf, 0, buf.Length)) > 0)
                            {
                                if (isAborted != null && isAborted())
                                {
                                    break;
                                }
                                zout.Write(buf, 0, n);
                                entryDone += n;
                                doneBytes += n;
                                winBytes += n;

                                DateTime now = DateTime.UtcNow;
                                double winSec = (now - winStart).TotalSeconds;
                                if (winSec >= 1.0)
                                {
                                    lastMbps = ((double)winBytes / 1048576.0) / winSec;
                                    winStart = now;
                                    winBytes = 0;
                                }

                                if (onProgress != null && ((now - lastEmit).TotalMilliseconds >= 150 || entryDone >= entryLen))
                                {
                                    lastEmit = now;
                                    double instMbps = lastMbps > 0 ? lastMbps : (((double)doneBytes / 1048576.0) / Math.Max(0.15, totalSw.Elapsed.TotalSeconds));
                                    double frac = Math.Min(1.0, (double)doneBytes / (double)totalBytes);
                                    double pctExact = 5.0 + frac * 27.0;
                                    if (pctExact > 32.0) pctExact = 32.0;
                                    double subPct = frac * 100.0;
                                    onProgress(
                                        pctExact,
                                        string.Format(CultureInfo.InvariantCulture, "{0:0.#} MB/s", instMbps),
                                        string.Format("\u0110ang gi\u1ea3i n\u00e9n ({0}/{1}): {2}", ei + 1, selected.Count, fileName),
                                        string.Format("{0} / {1} ({2:0.#}% gi\u1ea3i n\u00e9n)", FormatSize(doneBytes), FormatSize(totalBytes), subPct),
                                        doneBytes,
                                        totalBytes,
                                        subPct
                                    );
                                }
                            }
                            zout.Flush();
                            completedEntry = !(isAborted != null && isAborted());
                        }
                    }
                    finally
                    {
                        if (!completedEntry)
                        {
                            try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                        }
                    }

                    if (!completedEntry || (isAborted != null && isAborted()))
                    {
                        try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                        return false;
                    }

                    if (File.Exists(destPath)) File.Delete(destPath);
                    File.Move(partPath, destPath);
                    if (log != null)
                    {
                        log(string.Format("[Gi\u1ea3i n\u00e9n {0}/{1}] Xong {2} ({3}).", ei + 1, selected.Count, fileName, FormatSize(entryDone)));
                    }
                }
            }

            try { File.WriteAllText(okMarker, stamp, Encoding.UTF8); } catch { }
            return true;
        }
    }

    public static class FirmwareTgzExtractor
    {
        private static string ReadAsciiZ(byte[] buf, int offset, int len)
        {
            int end = offset;
            int max = offset + len;
            while (end < max && buf[end] != 0) end++;
            return Encoding.UTF8.GetString(buf, offset, end - offset).Trim();
        }

        private static long ParseTarSize(byte[] hdr, int offset, int len)
        {
            if ((hdr[offset] & 0x80) != 0)
            {
                // GNU base-256 positive integer encoding for files > 8GB
                long val = hdr[offset] & 0x7F;
                for (int i = 1; i < len; i++)
                {
                    val = (val << 8) | hdr[offset + i];
                }
                return val < 0 ? 0 : val;
            }
            string s = ReadAsciiZ(hdr, offset, len);
            if (string.IsNullOrEmpty(s)) return 0;
            try { return Convert.ToInt64(s, 8); }
            catch { return 0; }
        }

        private static bool IsAllZero(byte[] buf, int len)
        {
            for (int i = 0; i < len; i++) if (buf[i] != 0) return false;
            return true;
        }

        private static int ReadExactOrEof(Stream s, byte[] buf, int count)
        {
            int tot = 0;
            while (tot < count)
            {
                int n = s.Read(buf, tot, count - tot);
                if (n <= 0) break;
                tot += n;
            }
            return tot;
        }

        private static void SkipStreamBytes(Stream s, long count)
        {
            if (count <= 0) return;
            byte[] tmp = new byte[65536];
            long rem = count;
            while (rem > 0)
            {
                int toRead = (int)Math.Min(tmp.Length, rem);
                int n = s.Read(tmp, 0, toRead);
                if (n <= 0) break;
                rem -= n;
            }
        }

        private static string ParsePaxValue(byte[] paxData, string targetKey)
        {
            string txt = Encoding.UTF8.GetString(paxData);
            string[] lines = txt.Split(new[] { '\n' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < lines.Length; i++)
            {
                int sp = lines[i].IndexOf(' ');
                if (sp < 0) continue;
                string kv = lines[i].Substring(sp + 1);
                int eq = kv.IndexOf('=');
                if (eq > 0 && kv.Substring(0, eq) == targetKey)
                {
                    return kv.Substring(eq + 1);
                }
            }
            return "";
        }

        public static string FindExtractedRoot(string dir)
        {
            if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) return "";
            if (File.Exists(Path.Combine(dir, "flash_all.bat")) || File.Exists(Path.Combine(dir, "flash_all_lock.bat")) || File.Exists(Path.Combine(dir, "flash_all_except_storage.bat")) || File.Exists(Path.Combine(dir, "flash_all_except_data_storage.bat")))
            {
                return dir;
            }
            try
            {
                string[] subs = Directory.GetDirectories(dir);
                for (int i = 0; i < subs.Length; i++)
                {
                    if (File.Exists(Path.Combine(subs[i], "flash_all.bat")) || File.Exists(Path.Combine(subs[i], "flash_all_lock.bat")) || File.Exists(Path.Combine(subs[i], "flash_all_except_storage.bat")) || File.Exists(Path.Combine(subs[i], "flash_all_except_data_storage.bat")))
                    {
                        return subs[i];
                    }
                }
            }
            catch { }
            return dir;
        }

        public static bool ExtractWithProgress(string tgzPath, string destDir, Action<long, long, string> onProgress, Func<bool> isAborted)
        {
            if (!File.Exists(tgzPath)) throw new FileNotFoundException("Khong tim thay file .tgz.", tgzPath);
            if (!Directory.Exists(destDir)) Directory.CreateDirectory(destDir);

            FileInfo srcInfo = new FileInfo(tgzPath);
            string okMarker = Path.Combine(destDir, ".tt_tgz_ok.txt");
            string stamp = srcInfo.Length + "|" + srcInfo.LastWriteTimeUtc.Ticks;
            try
            {
                if (File.Exists(okMarker) && File.ReadAllText(okMarker, Encoding.UTF8).Trim() == stamp)
                {
                    string existingRoot = FindExtractedRoot(destDir);
                    if (Directory.Exists(Path.Combine(existingRoot, "images")))
                    {
                        if (onProgress != null) onProgress(srcInfo.Length, srcInfo.Length, "Da co san ROM giai nen");
                        return true;
                    }
                }
            }
            catch { }

            string fullDestRoot = Path.GetFullPath(destDir);
            if (!fullDestRoot.EndsWith("\\")) fullDestRoot += "\\";
            byte[] hdr = new byte[512];
            byte[] buf = new byte[262144];
            DateTime lastUi = DateTime.MinValue;
            string pendingLongName = "";
            string pendingPaxPath = "";
            long pendingPaxSize = -1;

            using (FileStream fs = new FileStream(tgzPath, FileMode.Open, FileAccess.Read, FileShare.Read, 262144))
            using (GZipStream gz = new GZipStream(fs, CompressionMode.Decompress))
            {
                while (true)
                {
                    if (isAborted != null && isAborted()) return false;
                    int r = ReadExactOrEof(gz, hdr, 512);
                    if (r < 512 || IsAllZero(hdr, 512)) break;

                    string name = ReadAsciiZ(hdr, 0, 100);
                    string prefix = ReadAsciiZ(hdr, 345, 155);
                    if (!string.IsNullOrEmpty(prefix)) name = prefix + "/" + name;
                    char typeFlag = (char)hdr[156];
                    long size = ParseTarSize(hdr, 124, 12);
                    long pad = (512 - (size % 512)) % 512;

                    if (typeFlag == 'L')
                    {
                        byte[] lb = new byte[(int)Math.Min(size, 65536)];
                        int lr = ReadExactOrEof(gz, lb, lb.Length);
                        pendingLongName = Encoding.UTF8.GetString(lb, 0, lr).TrimEnd('\0', '\r', '\n');
                        if (size > lb.Length) SkipStreamBytes(gz, size - lb.Length);
                        SkipStreamBytes(gz, pad);
                        continue;
                    }
                    if (typeFlag == 'x')
                    {
                        byte[] pb = new byte[(int)Math.Min(size, 65536)];
                        int pr = ReadExactOrEof(gz, pb, pb.Length);
                        if (pr > 0)
                        {
                            byte[] trimmed = new byte[pr];
                            Array.Copy(pb, trimmed, pr);
                            string pxPath = ParsePaxValue(trimmed, "path");
                            if (!string.IsNullOrEmpty(pxPath)) pendingPaxPath = pxPath;
                            string pxSize = ParsePaxValue(trimmed, "size");
                            long parsedPx;
                            if (!string.IsNullOrEmpty(pxSize) && long.TryParse(pxSize, out parsedPx)) pendingPaxSize = parsedPx;
                        }
                        if (size > pb.Length) SkipStreamBytes(gz, size - pb.Length);
                        SkipStreamBytes(gz, pad);
                        continue;
                    }

                    if (!string.IsNullOrEmpty(pendingPaxPath)) { name = pendingPaxPath; pendingPaxPath = ""; }
                    else if (!string.IsNullOrEmpty(pendingLongName)) { name = pendingLongName; pendingLongName = ""; }
                    if (pendingPaxSize >= 0) { size = pendingPaxSize; pad = (512 - (size % 512)) % 512; pendingPaxSize = -1; }

                    string rel = (name ?? "").Replace('/', '\\').TrimStart('\\');
                    if (string.IsNullOrEmpty(rel) || rel == "." || rel == "./" || rel.StartsWith("pax_global_header"))
                    {
                        SkipStreamBytes(gz, size + pad);
                        continue;
                    }

                    string outPath = Path.GetFullPath(Path.Combine(fullDestRoot, rel));
                    if (!outPath.StartsWith(fullDestRoot, StringComparison.OrdinalIgnoreCase))
                    {
                        SkipStreamBytes(gz, size + pad);
                        continue;
                    }

                    if (typeFlag == '5' || name.EndsWith("/"))
                    {
                        if (!Directory.Exists(outPath)) Directory.CreateDirectory(outPath);
                        SkipStreamBytes(gz, size + pad);
                        continue;
                    }

                    if (typeFlag != '\0' && typeFlag != '0')
                    {
                        SkipStreamBytes(gz, size + pad);
                        continue;
                    }

                    string parentDir = Path.GetDirectoryName(outPath);
                    if (!string.IsNullOrEmpty(parentDir) && !Directory.Exists(parentDir)) Directory.CreateDirectory(parentDir);

                    string fileLabel = Path.GetFileName(outPath);
                    using (FileStream outFs = new FileStream(outPath, FileMode.Create, FileAccess.Write, FileShare.None, 262144))
                    {
                        long rem = size;
                        while (rem > 0)
                        {
                            if (isAborted != null && isAborted()) return false;
                            int toRead = (int)Math.Min(buf.Length, rem);
                            int nr = gz.Read(buf, 0, toRead);
                            if (nr <= 0) throw new EndOfStreamException("File .tgz bi hong hoac thieu du lieu o " + fileLabel);
                            outFs.Write(buf, 0, nr);
                            rem -= nr;
                            DateTime now = DateTime.UtcNow;
                            if (onProgress != null && (now - lastUi).TotalMilliseconds >= 45)
                            {
                                lastUi = now;
                                onProgress(fs.Position, srcInfo.Length, fileLabel);
                            }
                        }
                    }
                    SkipStreamBytes(gz, pad);
                    if (onProgress != null) onProgress(fs.Position, srcInfo.Length, fileLabel);
                }
            }

            if (isAborted != null && isAborted()) return false;
            try { File.WriteAllText(okMarker, stamp, Encoding.UTF8); } catch { }
            return true;
        }
    }

    public class XiaomiFirmwareEntry
    {
        public string Codename = "";
        public string BaseCodename = "";
        public string Region = "MI";
        public string Name = "";
        public string Method = "";
        public string Branch = "";
        public string Version = "";
        public string Android = "";
        public string Size = "";
        public string Md5 = "";
        public string Link = "";
        public string Date = "";
        public string FileName = "";
    }

    public class XiaomiFirmwareCatalog
    {
        private readonly string _cacheFile;
        private readonly object _lock = new object();
        private List<XiaomiFirmwareEntry> _entries = null;
        private DateTime _loadedUtc = DateTime.MinValue;

        private static readonly string[] RegionSuffixes = new[] {
            "_eea_global", "_id_global", "_tw_global", "_in_global",
            "_ru_global", "_tr_global", "_jp_global", "_kr_global", "_global"
        };
        private static readonly string[] RegionCodes = new[] {
            "EU", "ID", "TW", "IN", "RU", "TR", "JP", "KR", "MI"
        };

        private static readonly Dictionary<string, string> CodenameAliases = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            { "gust", "gale" },
            { "tides", "moon" },
            { "pond", "lake" },
            { "aether", "earth" },
            { "wind", "fog" },
            { "rain", "fog" },
            { "iron", "gold" },
            { "miel", "fleur" },
            { "vida", "viva" },
            { "selenes", "selene" },
            { "camellian", "camellia" },
            { "angelican", "angelica" },
            { "cattail", "angelica" },
            { "blossom", "dandelion" },
            { "dandelion_c3l2", "dandelion" },
            { "galahad", "lancelot" },
            { "merlinnfc", "merlin" },
            { "rubypro", "ruby" },
            { "rubyplus", "ruby" },
            { "pissarropro", "pissarro" },
            { "flame", "air" },
            { "citrine", "beryl" },
            { "rosemary_p", "rosemary" },
            { "emerald_r", "emerald" },
            { "emerald_p", "emerald" },
            { "begoniain", "begonia" },
            { "sunny", "mojito" },
            { "topaz", "tapas" },
            { "sapphiren", "sapphire" },
            { "spesn", "spes" },
            { "sweet_k6a", "sweet" }
        };

        public XiaomiFirmwareCatalog(string cacheDir)
        {
            try { if (!Directory.Exists(cacheDir)) Directory.CreateDirectory(cacheDir); } catch { }
            _cacheFile = Path.Combine(cacheDir, "mi_latest.yml");
        }

        public static string StripRegionSuffix(string rawCodename, out string regionCode)
        {
            string c = (rawCodename ?? "").Trim().ToLowerInvariant();
            for (int i = 0; i < RegionSuffixes.Length; i++)
            {
                if (c.EndsWith(RegionSuffixes[i], StringComparison.OrdinalIgnoreCase))
                {
                    regionCode = RegionCodes[i];
                    return c.Substring(0, c.Length - RegionSuffixes[i].Length);
                }
            }
            regionCode = "CN";
            return c;
        }

        public static string RegionLabel(string code)
        {
            switch ((code ?? "").ToUpperInvariant())
            {
                case "MI": return "Qu\u1ed1c t\u1ebf (Global MI)";
                case "EU": return "Ch\u00e2u \u00c2u (EEA EU)";
                case "CN": return "N\u1ed9i \u0111\u1ecba Trung Qu\u1ed1c (CN)";
                case "ID": return "Indonesia (ID)";
                case "TW": return "\u0110\u00e0i Loan (TW)";
                case "IN": return "\u1ea4n \u0110\u1ed9 (IN)";
                case "RU": return "Nga (RU)";
                case "TR": return "Th\u1ed5 Nh\u0129 K\u1ef3 (TR)";
                case "JP": return "Nh\u1eadt B\u1ea3n (JP)";
                case "KR": return "H\u00e0n Qu\u1ed1c (KR)";
                default: return code;
            }
        }

        public static string CleanCommercialName(string raw)
        {
            string s = (raw ?? "").Trim();
            s = Regex.Replace(s, @"\s+(Global|EEA|China|India|Indonesia|Taiwan|Russia|Turkey|Japan|Korea)$", "", RegexOptions.IgnoreCase).Trim();
            return s;
        }

        public static List<XiaomiFirmwareEntry> ParseLatestYaml(string yamlText)
        {
            List<XiaomiFirmwareEntry> list = new List<XiaomiFirmwareEntry>();
            if (string.IsNullOrEmpty(yamlText)) return list;
            XiaomiFirmwareEntry cur = null;
            string[] lines = yamlText.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < lines.Length; i++)
            {
                string line = lines[i];
                bool isNew = line.StartsWith("- ");
                string clean = isNew ? line.Substring(2).Trim() : line.Trim();
                int colon = clean.IndexOf(':');
                if (colon <= 0) continue;
                string key = clean.Substring(0, colon).Trim().ToLowerInvariant();
                string val = clean.Substring(colon + 1).Trim();
                if ((val.StartsWith("'") && val.EndsWith("'")) || (val.StartsWith("\"") && val.EndsWith("\"")))
                {
                    if (val.Length >= 2) val = val.Substring(1, val.Length - 2);
                }
                if (val == "null") val = "";

                if (isNew)
                {
                    if (cur != null && !string.IsNullOrEmpty(cur.Codename)) list.Add(cur);
                    cur = new XiaomiFirmwareEntry();
                }
                if (cur == null) continue;

                switch (key)
                {
                    case "android": cur.Android = val; break;
                    case "branch": cur.Branch = val; break;
                    case "codename":
                        cur.Codename = val;
                        string rgn;
                        cur.BaseCodename = StripRegionSuffix(val, out rgn);
                        cur.Region = rgn;
                        break;
                    case "date": cur.Date = val; break;
                    case "link":
                        cur.Link = val;
                        if (!string.IsNullOrEmpty(val))
                        {
                            int sl = val.LastIndexOf('/');
                            cur.FileName = sl >= 0 ? val.Substring(sl + 1) : "";
                        }
                        break;
                    case "md5": cur.Md5 = val; break;
                    case "method": cur.Method = val; break;
                    case "name": cur.Name = val; break;
                    case "size": cur.Size = val; break;
                    case "version": cur.Version = val; break;
                }
            }
            if (cur != null && !string.IsNullOrEmpty(cur.Codename)) list.Add(cur);
            return list;
        }

        public List<XiaomiFirmwareEntry> GetEntries(bool forceRefresh)
        {
            lock (_lock)
            {
                if (!forceRefresh && _entries != null && (DateTime.UtcNow - _loadedUtc).TotalHours < 6)
                {
                    return _entries;
                }
            }

            string yaml = "";
            bool cacheFresh = false;
            try
            {
                if (!forceRefresh && File.Exists(_cacheFile))
                {
                    FileInfo fi = new FileInfo(_cacheFile);
                    if (fi.Length > 50000 && (DateTime.UtcNow - fi.LastWriteTimeUtc).TotalHours < 6)
                    {
                        yaml = File.ReadAllText(_cacheFile, Encoding.UTF8);
                        cacheFresh = true;
                    }
                }
            }
            catch { }

            if (!cacheFresh)
            {
                string[] ymlUrls = new[] {
                    "https://raw.githubusercontent.com/XiaomiFirmwareUpdater/miui-updates-tracker/master/data/latest.yml",
                    "https://cdn.jsdelivr.net/gh/XiaomiFirmwareUpdater/miui-updates-tracker@master/data/latest.yml"
                };
                for (int ui = 0; ui < ymlUrls.Length; ui++)
                {
                    try
                    {
                        HttpWebRequest req = (HttpWebRequest)WebRequest.Create(ymlUrls[ui]);
                        req.Method = "GET";
                        req.UserAgent = "TT-Mobile-Bridge/2.9";
                        req.Timeout = 25000;
                        req.ReadWriteTimeout = 25000;
                        using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                        using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                        {
                            string candidate = sr.ReadToEnd();
                            if (!string.IsNullOrEmpty(candidate) && candidate.Length > 50000)
                            {
                                yaml = candidate;
                                try { File.WriteAllText(_cacheFile, yaml, Encoding.UTF8); } catch { }
                                break;
                            }
                        }
                    }
                    catch { }
                }
                if (string.IsNullOrEmpty(yaml))
                {
                    try
                    {
                        if (File.Exists(_cacheFile)) yaml = File.ReadAllText(_cacheFile, Encoding.UTF8);
                    }
                    catch { }
                }
            }

            List<XiaomiFirmwareEntry> parsed = ParseLatestYaml(yaml);
            if (parsed.Count > 0)
            {
                lock (_lock)
                {
                    _entries = parsed;
                    _loadedUtc = DateTime.UtcNow;
                }
            }
            lock (_lock)
            {
                return _entries ?? new List<XiaomiFirmwareEntry>();
            }
        }

        private List<XiaomiFirmwareEntry> CollectEntriesForTarget(List<XiaomiFirmwareEntry> all, string target)
        {
            List<XiaomiFirmwareEntry> result = new List<XiaomiFirmwareEntry>();
            for (int i = 0; i < all.Count; i++)
            {
                if (string.Equals(all[i].BaseCodename, target, StringComparison.OrdinalIgnoreCase))
                {
                    result.Add(all[i]);
                }
            }
            if (result.Count == 0)
            {
                string mapped;
                if (CodenameAliases.TryGetValue(target, out mapped) && !string.Equals(mapped, target, StringComparison.OrdinalIgnoreCase))
                {
                    for (int i = 0; i < all.Count; i++)
                    {
                        if (string.Equals(all[i].BaseCodename, mapped, StringComparison.OrdinalIgnoreCase))
                        {
                            result.Add(all[i]);
                        }
                    }
                }
            }
            if (result.Count == 0 && target.Length > 4)
            {
                string alt = "";
                if (target.EndsWith("_4g", StringComparison.OrdinalIgnoreCase)) alt = target.Substring(0, target.Length - 3);
                else if (target.EndsWith("_p", StringComparison.OrdinalIgnoreCase) || target.EndsWith("_r", StringComparison.OrdinalIgnoreCase)) alt = target.Substring(0, target.Length - 2);
                else if (target.EndsWith("n", StringComparison.OrdinalIgnoreCase)) alt = target.Substring(0, target.Length - 1);
                if (!string.IsNullOrEmpty(alt))
                {
                    for (int i = 0; i < all.Count; i++)
                    {
                        if (string.Equals(all[i].BaseCodename, alt, StringComparison.OrdinalIgnoreCase))
                        {
                            result.Add(all[i]);
                        }
                    }
                }
            }
            return result;
        }

        public string LookupCommercialName(string codenameRaw)
        {
            string unused;
            string target = StripRegionSuffix(codenameRaw, out unused);
            if (string.IsNullOrEmpty(target)) return "";
            List<XiaomiFirmwareEntry> matched = CollectEntriesForTarget(GetEntries(false), target);
            for (int i = 0; i < matched.Count; i++)
            {
                if (!string.IsNullOrEmpty(matched[i].Name))
                {
                    return CleanCommercialName(matched[i].Name);
                }
            }
            return "";
        }

        public List<XiaomiFirmwareEntry> FindByCodename(string codenameRaw, bool forceRefresh)
        {
            string unused;
            string target = StripRegionSuffix(codenameRaw, out unused);
            if (string.IsNullOrEmpty(target)) return new List<XiaomiFirmwareEntry>();
            return CollectEntriesForTarget(GetEntries(forceRefresh), target);
        }

        public List<XiaomiFirmwareEntry> FindByCodename(string codenameRaw)
        {
            return FindByCodename(codenameRaw, false);
        }
    }

    public static class MiOtaValidator
    {
        private static readonly byte[] AesKey = Encoding.ASCII.GetBytes("miuiotavalided11");
        private static readonly byte[] AesIv = Encoding.ASCII.GetBytes("0102030405060708");
        private const string RsaModHex = "B375FF78C539E8E11CE5BBAF7E75DE0FEF57E312AC22663B43763E158FF171D44822FCA928F8EAC60A95E78F3E55FFC7D951DE517B0C82269E02A6E6340C0F054D077B4A74625504399F41927E9D2A78AE11EF46ECF78BDEDC7AAA39DFF98E5A72D7FB2302414C625E7DAEF0B7E399E2934205F80F1E44D6FB7546962A0FF2B1DB9CBC99F7C05D371AEF70BA891C24DB970A2685547AE2CCAA3F5FDE54EA8404A7874FE2244D71590331151A16B41722A00707044FFF39D735BDDC58A20B51D8A6E6CB4A22B572B6ED0D52B6868E33356CC708F7C07CA4109F556A5ED862C314D9DB98B81586EEC92C19EF17D786A27070B2AEC4DF6E4421C11BC295F55E53EF";

        private static byte[] HexToBytes(string hex)
        {
            byte[] res = new byte[hex.Length / 2];
            for (int i = 0; i < res.Length; i++)
            {
                res[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16);
            }
            return res;
        }

        private static BigInteger BigIntFromUnsignedBigEndian(byte[] bigEndian)
        {
            byte[] le = new byte[bigEndian.Length + 1];
            for (int i = 0; i < bigEndian.Length; i++)
            {
                le[bigEndian.Length - 1 - i] = bigEndian[i];
            }
            le[bigEndian.Length] = 0;
            return new BigInteger(le);
        }

        public static string EncryptAesBase64(string plainJson)
        {
            using (AesManaged aes = new AesManaged())
            {
                aes.KeySize = 128;
                aes.Key = AesKey;
                aes.IV = AesIv;
                aes.Mode = CipherMode.CBC;
                aes.Padding = PaddingMode.PKCS7;
                byte[] plain = Encoding.UTF8.GetBytes(plainJson);
                using (ICryptoTransform enc = aes.CreateEncryptor())
                {
                    byte[] cipher = enc.TransformFinalBlock(plain, 0, plain.Length);
                    return Convert.ToBase64String(cipher);
                }
            }
        }

        public static string DecryptAesBase64(string b64Cipher)
        {
            using (AesManaged aes = new AesManaged())
            {
                aes.KeySize = 128;
                aes.Key = AesKey;
                aes.IV = AesIv;
                aes.Mode = CipherMode.CBC;
                aes.Padding = PaddingMode.PKCS7;
                byte[] cipher = Convert.FromBase64String((b64Cipher ?? "").Trim());
                using (ICryptoTransform dec = aes.CreateDecryptor())
                {
                    byte[] plain = dec.TransformFinalBlock(cipher, 0, cipher.Length);
                    return Encoding.UTF8.GetString(plain);
                }
            }
        }

        public static Dictionary<string, object> DecryptValidateToken(string validateBase64)
        {
            byte[] encBytes = Convert.FromBase64String((validateBase64 ?? "").Trim());
            BigInteger mod = BigIntFromUnsignedBigEndian(HexToBytes(RsaModHex));
            BigInteger exp = new BigInteger(65537);
            BigInteger c = BigIntFromUnsignedBigEndian(encBytes);
            BigInteger m = BigInteger.ModPow(c, exp, mod);
            byte[] mLe = m.ToByteArray();
            byte[] decBe = new byte[256];
            int copyLen = Math.Min(mLe.Length, 256);
            for (int i = 0; i < copyLen; i++)
            {
                decBe[255 - i] = mLe[i];
            }
            if (decBe[0] != 0x00 || decBe[1] != 0x01)
            {
                throw new InvalidOperationException("Validate token sai dinh dang PKCS#1.");
            }
            int sep = -1;
            for (int i = 2; i < decBe.Length; i++)
            {
                if (decBe[i] == 0x00) { sep = i; break; }
            }
            if (sep < 0) throw new InvalidOperationException("Khong tim thay diem tach payload Validate.");
            string jsonStr = Encoding.UTF8.GetString(decBe, sep + 1, decBe.Length - sep - 1).Replace("}{", ",");
            JavaScriptSerializer js = new JavaScriptSerializer();
            return js.Deserialize<Dictionary<string, object>>(jsonStr);
        }

        public static Dictionary<string, object> RequestOta(Dictionary<string, string> info, string md5)
        {
            int zoneVal = 2;
            string rz;
            if (info.TryGetValue("romzone", out rz)) int.TryParse((rz ?? "").Trim(), out zoneVal);
            Dictionary<string, object> opt = new Dictionary<string, object>();
            opt["zone"] = zoneVal;

            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["d"] = info.ContainsKey("device") ? info["device"] : "";
            payload["v"] = info.ContainsKey("version") ? info["version"] : "";
            payload["c"] = info.ContainsKey("codebase") ? info["codebase"] : "";
            payload["b"] = info.ContainsKey("branch") ? info["branch"] : "";
            payload["sn"] = info.ContainsKey("sn") ? info["sn"] : "";
            payload["l"] = "en-US";
            payload["f"] = "1";
            payload["options"] = opt;
            payload["pkg"] = md5 ?? "";

            JavaScriptSerializer js = new JavaScriptSerializer();
            string encB64 = EncryptAesBase64(js.Serialize(payload));
            string body = "q=" + Uri.EscapeDataString(encB64) + "&t=&s=1";
            byte[] postBytes = Encoding.ASCII.GetBytes(body);

            HttpWebRequest req = (HttpWebRequest)WebRequest.Create("http://update.miui.com/updates/miotaV3.php");
            req.Method = "POST";
            req.UserAgent = "MiTunes_UserAgent_v3.0";
            req.ContentType = "application/x-www-form-urlencoded";
            req.Timeout = 15000;
            req.ReadWriteTimeout = 15000;
            req.ContentLength = postBytes.Length;
            using (Stream rs = req.GetRequestStream())
            {
                rs.Write(postBytes, 0, postBytes.Length);
            }
            string rawResp = "";
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
            {
                rawResp = sr.ReadToEnd();
            }
            string decJson = DecryptAesBase64(rawResp);
            return js.Deserialize<Dictionary<string, object>>(decJson);
        }

        public static List<Dictionary<string, object>> ExtractAllowedPackages(object root)
        {
            List<Dictionary<string, object>> list = new List<Dictionary<string, object>>();
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            WalkNode(root, list, seen);
            return list;
        }

        private static void WalkNode(object node, List<Dictionary<string, object>> list, HashSet<string> seen)
        {
            if (node is Dictionary<string, object>)
            {
                Dictionary<string, object> d = (Dictionary<string, object>)node;
                if (d.ContainsKey("Validate"))
                {
                    string md5 = d.ContainsKey("md5") ? Convert.ToString(d["md5"] ?? "") : "";
                    if (!seen.Contains(md5))
                    {
                        seen.Add(md5);
                        list.Add(d);
                    }
                }
                foreach (KeyValuePair<string, object> kv in d)
                {
                    WalkNode(kv.Value, list, seen);
                }
            }
            else if (node is System.Collections.IEnumerable && !(node is string))
            {
                foreach (object item in (System.Collections.IEnumerable)node)
                {
                    WalkNode(item, list, seen);
                }
            }
        }
    }

    public static class MiAssistantAdbClient
    {
        private static int ReadExact(NetworkStream ns, byte[] buf, int count)
        {
            int tot = 0;
            while (tot < count)
            {
                int n = ns.Read(buf, tot, count - tot);
                if (n <= 0) break;
                tot += n;
            }
            return tot;
        }

        private static void SendAdbService(NetworkStream ns, string svc)
        {
            byte[] payload = Encoding.UTF8.GetBytes(svc);
            string hdr = payload.Length.ToString("x4") + Encoding.UTF8.GetString(payload);
            byte[] raw = Encoding.UTF8.GetBytes(hdr);
            ns.Write(raw, 0, raw.Length);
            ns.Flush();

            byte[] st = new byte[4];
            if (ReadExact(ns, st, 4) < 4) throw new IOException("ADB daemon khong phan hoi.");
            string tag = Encoding.ASCII.GetString(st);
            if (tag == "OKAY") return;
            if (tag == "FAIL")
            {
                byte[] lenBuf = new byte[4];
                string msg = "ADB FAIL";
                if (ReadExact(ns, lenBuf, 4) == 4)
                {
                    int mLen = 0;
                    if (int.TryParse(Encoding.ASCII.GetString(lenBuf), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out mLen) && mLen > 0 && mLen < 4096)
                    {
                        byte[] mb = new byte[mLen];
                        int mr = ReadExact(ns, mb, mLen);
                        msg = Encoding.UTF8.GetString(mb, 0, mr);
                    }
                }
                throw new InvalidOperationException(msg);
            }
            throw new IOException("Trang thai ADB khong hop le: " + tag);
        }

        public static string QueryCommand(string serial, string cmd, int timeoutMs)
        {
            using (TcpClient client = new TcpClient())
            {
                client.ReceiveTimeout = timeoutMs;
                client.SendTimeout = timeoutMs;
                client.Connect("127.0.0.1", 5037);
                using (NetworkStream ns = client.GetStream())
                {
                    SendAdbService(ns, "host:transport:" + serial);
                    SendAdbService(ns, cmd);
                    using (MemoryStream ms = new MemoryStream())
                    {
                        byte[] buf = new byte[4096];
                        while (true)
                        {
                            int n = ns.Read(buf, 0, buf.Length);
                            if (n <= 0) break;
                            ms.Write(buf, 0, n);
                        }
                        return Encoding.UTF8.GetString(ms.ToArray()).Trim();
                    }
                }
            }
        }

        public static Dictionary<string, string> ReadDeviceInfo(string serial)
        {
            string[] fields = new[] { "device", "version", "codebase", "branch", "region", "romzone", "language", "sn", "carrier", "recoveryversion" };
            Dictionary<string, string> info = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < fields.Length; i++)
            {
                try
                {
                    info[fields[i]] = QueryCommand(serial, "get" + fields[i] + ":", 3500);
                }
                catch
                {
                    info[fields[i]] = "";
                }
            }
            return info;
        }

        public static bool RunSideload(
            string serial,
            string zipPath,
            string validateToken,
            Func<bool> isAborted,
            Action<int, double, long, long, string, string> onProgress,
            Action<string> onLog)
        {
            const int ChunkSize = 65536;
            FileInfo fi = new FileInfo(zipPath);
            long fileSize = fi.Length;
            long totalBlocks = Math.Max(1L, (fileSize + ChunkSize - 1L) / ChunkSize);
            HashSet<long> pass1 = new HashSet<long>();
            HashSet<long> pass2 = new HashSet<long>();
            int phase = 1;
            bool nearEnd = false;
            byte[] blockBuf = new byte[ChunkSize];
            byte[] reqBuf = new byte[32];

            using (TcpClient client = new TcpClient())
            {
                client.ReceiveTimeout = 120000;
                client.SendTimeout = 30000;
                client.NoDelay = true;
                client.Connect("127.0.0.1", 5037);
                using (NetworkStream ns = client.GetStream())
                using (FileStream fs = new FileStream(zipPath, FileMode.Open, FileAccess.Read, FileShare.Read, ChunkSize))
                {
                    SendAdbService(ns, "host:transport:" + serial);
                    string svc = string.Format("sideload-host:{0}:{1}:{2}:0", fileSize, ChunkSize, validateToken ?? "");
                    SendAdbService(ns, svc);
                    if (onLog != null) onLog("Da mo kenh Mi Assistant sideload-host (" + FirmwareZipExtractor.FormatSize(fileSize) + ").");

                    DateTime winStart = DateTime.UtcNow;
                    long winBytes = 0;
                    DateTime lastUi = DateTime.MinValue;
                    string lastSpeed = "0 MB/s";

                    while (true)
                    {
                        if (isAborted != null && isAborted()) return false;

                        int n = 0;
                        try { n = ns.Read(reqBuf, 0, 8); }
                        catch (Exception ex)
                        {
                            if (nearEnd)
                            {
                                if (onLog != null) onLog("Thiet bi da thoat che do Sideload de khoi dong lai sau khi nap ~100%.");
                                return true;
                            }
                            throw new IOException("Mat ket noi khi dang truyen Mi Assistant: " + ex.Message);
                        }

                        if (n <= 0)
                        {
                            if (nearEnd) return true;
                            throw new IOException("Ket noi Mi Assistant bi dong dot ngot.");
                        }

                        string tok = Encoding.ASCII.GetString(reqBuf, 0, n).Trim();
                        if (tok.StartsWith("DONEDONE", StringComparison.OrdinalIgnoreCase))
                        {
                            return true;
                        }
                        if (tok.StartsWith("FAIL", StringComparison.OrdinalIgnoreCase))
                        {
                            throw new InvalidOperationException("Mi Recovery tu choi goi ROM (FAIL): " + tok);
                        }

                        Match dm = Regex.Match(tok, @"^\d+");
                        if (!dm.Success)
                        {
                            throw new InvalidOperationException("Phan hoi Mi Assistant khong mong doi: " + tok);
                        }

                        long block = long.Parse(dm.Value);
                        long offset = block * ChunkSize;
                        if (offset >= fileSize)
                        {
                            if (nearEnd) return true;
                            break;
                        }
                        int toSend = (int)Math.Min((long)ChunkSize, fileSize - offset);
                        if (fs.Position != offset) fs.Seek(offset, SeekOrigin.Begin);
                        int got = 0;
                        while (got < toSend)
                        {
                            int r = fs.Read(blockBuf, got, toSend - got);
                            if (r <= 0) break;
                            got += r;
                        }
                        ns.Write(blockBuf, 0, got);
                        winBytes += got;

                        if (!pass1.Contains(block)) pass1.Add(block);
                        else if (!pass2.Contains(block)) pass2.Add(block);

                        if (phase == 1 && pass1.Count >= totalBlocks)
                        {
                            phase = 2;
                            if (onLog != null) onLog("Da truyen 100% goi ROM — dang xac thuc & cai dat tren dien thoai...");
                        }

                        DateTime now = DateTime.UtcNow;
                        double ws = (now - winStart).TotalSeconds;
                        if (ws >= 0.45)
                        {
                            lastSpeed = FirmwareZipExtractor.FormatSize((long)(winBytes / ws)) + "/s";
                            winStart = now;
                            winBytes = 0;
                        }

                        if ((now - lastUi).TotalMilliseconds >= 80)
                        {
                            lastUi = now;
                            if (phase == 1)
                            {
                                double pct = Math.Min(49.9, (pass1.Count * 50.0) / totalBlocks);
                                if (onProgress != null) onProgress(1, pct, (long)pass1.Count * ChunkSize, fileSize, lastSpeed, "Dang truyen goi ROM sang dien thoai...");
                            }
                            else
                            {
                                double pct = Math.Min(99.0, 50.0 + ((pass2.Count * 49.0) / totalBlocks));
                                if (pct >= 98.0) nearEnd = true;
                                if (onProgress != null) onProgress(2, pct, (long)pass2.Count * ChunkSize, fileSize, lastSpeed, "Dang giai nen & cai dat HyperOS/MIUI...");
                            }
                        }
                    }
                }
            }
            return true;
        }
    }

    public class XiaomiFastbootStep
    {
        public string RawArgs = "";
        public string DisplayLabel = "";
        public string Partition = "";
        public string ImagePath = "";
        public long ByteSize = 0;
        public bool IsLockCommand = false;
        public bool IsReboot = false;
    }

    public class XiaomiFastbootPlan
    {
        public string BatPath = "";
        public string BatDir = "";
        public string ExpectedProductPattern = "";
        public int RomAntiVersion = -1;
        public long TotalBytes = 0;
        public bool HasWipeCommand = false;
        public bool HasLockCommand = false;
        public List<XiaomiFastbootStep> Steps = new List<XiaomiFastbootStep>();
    }

    public static class XiaomiFastbootScriptParser
    {
        public static string FindScriptPath(string dir, string dataMode)
        {
            string root = FirmwareTgzExtractor.FindExtractedRoot(dir);
            if (string.IsNullOrEmpty(root) || !Directory.Exists(root)) return "";

            string[] candidates;
            if (dataMode == "wipe_lock")
            {
                candidates = new[] { "flash_all_lock.bat" };
            }
            else if (dataMode == "wipe")
            {
                candidates = new[] { "flash_all.bat" };
            }
            else
            {
                candidates = new[] { "flash_all_except_data_storage.bat", "flash_all_except_storage.bat" };
            }

            for (int i = 0; i < candidates.Length; i++)
            {
                string p = Path.Combine(root, candidates[i]);
                if (File.Exists(p)) return p;
            }
            return "";
        }

        public static string ResolveScriptPath(string localPath, string workRoot, string dataMode)
        {
            if (!string.IsNullOrEmpty(localPath) && localPath.EndsWith(".bat", StringComparison.OrdinalIgnoreCase))
            {
                string dir = Path.GetDirectoryName(localPath) ?? "";
                string sibling = FindScriptPath(dir, dataMode);
                if (!string.IsNullOrEmpty(sibling)) return sibling;
                return localPath;
            }
            return FindScriptPath(workRoot, dataMode);
        }

        private static List<string> TokenizeArgs(string cmdLine)
        {
            List<string> args = new List<string>();
            StringBuilder cur = new StringBuilder();
            bool inQuote = false;
            for (int i = 0; i < cmdLine.Length; i++)
            {
                char ch = cmdLine[i];
                if (ch == '"')
                {
                    inQuote = !inQuote;
                    continue;
                }
                if (!inQuote && char.IsWhiteSpace(ch))
                {
                    if (cur.Length > 0) { args.Add(cur.ToString()); cur.Length = 0; }
                }
                else
                {
                    cur.Append(ch);
                }
            }
            if (cur.Length > 0) args.Add(cur.ToString());
            return args;
        }

        public static XiaomiFastbootPlan Parse(string batPath, string dataMode, bool confirmLock)
        {
            if (string.IsNullOrEmpty(batPath) || !File.Exists(batPath))
            {
                throw new FileNotFoundException("Khong tim thay kich ban nap Xiaomi (.bat).", batPath);
            }
            XiaomiFastbootPlan plan = new XiaomiFastbootPlan();
            plan.BatPath = batPath;
            plan.BatDir = Path.GetDirectoryName(batPath) ?? "";
            string batDirSlash = plan.BatDir.EndsWith("\\") ? plan.BatDir : (plan.BatDir + "\\");

            string[] lines = File.ReadAllLines(batPath, Encoding.UTF8);
            for (int i = 0; i < lines.Length; i++)
            {
                string raw = (lines[i] ?? "").Trim();
                if (string.IsNullOrEmpty(raw)) continue;

                Match mAnti = Regex.Match(raw, @"CURRENT_ANTI_VER\s*=\s*(\d+)", RegexOptions.IgnoreCase);
                if (mAnti.Success)
                {
                    int av;
                    if (int.TryParse(mAnti.Groups[1].Value, out av)) plan.RomAntiVersion = av;
                }

                if (raw.IndexOf("getvar", StringComparison.OrdinalIgnoreCase) >= 0 && raw.IndexOf("product", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    Match mProd = Regex.Match(raw, @"\^product:\s*\*?([A-Za-z0-9_\-\|]+)");
                    if (mProd.Success)
                    {
                        plan.ExpectedProductPattern = mProd.Groups[1].Value.Trim();
                    }
                    else
                    {
                        MatchCollection mMulti = Regex.Matches(raw, @"/c:""\^product:\s*\*?([A-Za-z0-9_\-]+)""");
                        if (mMulti.Count > 0)
                        {
                            List<string> pList = new List<string>();
                            for (int mi = 0; mi < mMulti.Count; mi++) pList.Add(mMulti[mi].Groups[1].Value.Trim());
                            plan.ExpectedProductPattern = string.Join("|", pList.ToArray());
                        }
                    }
                    continue;
                }

                string lower = raw.ToLowerInvariant();
                if (!lower.StartsWith("fastboot")) continue;
                if (lower.Contains(" getvar ") || lower.Contains(" || exit") && lower.Contains("findstr")) continue;

                int orIdx = raw.IndexOf("||");
                if (orIdx > 0) raw = raw.Substring(0, orIdx).Trim();
                int andIdx = raw.IndexOf("&&");
                if (andIdx > 0) raw = raw.Substring(0, andIdx).Trim();

                string clean = Regex.Replace(raw, @"^fastboot(\.exe)?\s+", "", RegexOptions.IgnoreCase).Trim();
                clean = clean.Replace("%*", "").Trim();
                clean = Regex.Replace(clean, @"%~dp0", batDirSlash.Replace("$", "$$"), RegexOptions.IgnoreCase);

                List<string> toks = TokenizeArgs(clean);
                if (toks.Count == 0) continue;

                string verb = toks[0].ToLowerInvariant();
                if (verb == "getvar") continue;

                bool isLockCmd = (verb == "oem" && toks.Count > 1 && toks[1].Equals("lock", StringComparison.OrdinalIgnoreCase)) ||
                                 (verb == "flashing" && toks.Count > 1 && toks[1].Equals("lock", StringComparison.OrdinalIgnoreCase));

                string partTok = toks.Count > 1 ? toks[1].ToLowerInvariant() : "";
                bool isWipeCmd = verb == "-w" ||
                                 ((verb == "erase" || verb == "flash" || verb == "format") && (partTok == "userdata" || partTok == "metadata"));
                for (int wi = 1; wi < toks.Count && !isWipeCmd; wi++)
                {
                    if (toks[wi] == "-w") isWipeCmd = true;
                }
                if (isWipeCmd)
                {
                    if (dataMode != "wipe" && dataMode != "wipe_lock")
                    {
                        throw new InvalidOperationException("Kich ban .bat chua lenh xoa du lieu (" + string.Join(" ", toks.ToArray()) + ") nhung ban dang chon 'Giu du lieu'. Hay chon 'Chay trang' hoac dung goi ROM co flash_all_except_storage.bat!");
                    }
                    plan.HasWipeCommand = true;
                }

                if (isLockCmd && (dataMode != "wipe_lock" || !confirmLock))
                {
                    continue;
                }
                if (isLockCmd) plan.HasLockCommand = true;

                XiaomiFastbootStep step = new XiaomiFastbootStep();
                step.IsLockCommand = isLockCmd;
                step.IsReboot = (verb == "reboot");

                List<string> quoted = new List<string>();
                for (int ti = 0; ti < toks.Count; ti++)
                {
                    string t = toks[ti];
                    quoted.Add(t.Contains(" ") ? ("\"" + t + "\"") : t);
                }
                step.RawArgs = string.Join(" ", quoted.ToArray());

                if (verb == "flash" && toks.Count >= 3)
                {
                    step.Partition = toks[1];
                    string img = toks[2].Replace('/', '\\');
                    step.ImagePath = img;
                    toks[2] = img;
                    quoted[2] = img.Contains(" ") ? ("\"" + img + "\"") : img;
                    step.RawArgs = string.Join(" ", quoted.ToArray());
                    if (!File.Exists(img))
                    {
                        throw new FileNotFoundException("Thieu file anh trong goi ROM Fastboot: " + Path.GetFileName(img), img);
                    }
                    long sz = new FileInfo(img).Length;
                    step.ByteSize = sz;
                    plan.TotalBytes += sz;
                    step.DisplayLabel = "flash " + step.Partition + " (" + Path.GetFileName(img) + ")";
                }
                else
                {
                    step.DisplayLabel = string.Join(" ", toks.ToArray());
                }
                plan.Steps.Add(step);
            }
            return plan;
        }
    }

    public class OplusOtaCatalog
    {
        private readonly object _lock = new object();
        private readonly Dictionary<string, List<Dictionary<string, object>>> _cache = new Dictionary<string, List<Dictionary<string, object>>>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, DateTime> _cacheTime = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);

        private sealed class OplusServerSpec
        {
            public string Code;
            public string Url;
            public string PubKey;
            public string Negotiation;
        }

        private sealed class OplusRegionProbe
        {
            public string Region;
            public string Nv;
            public string Carrier;
            public string Server;
        }

        private static readonly Dictionary<string, OplusServerSpec> Servers = new Dictionary<string, OplusServerSpec>(StringComparer.OrdinalIgnoreCase)
        {
            {
                "EU", new OplusServerSpec {
                    Code = "EU",
                    Url = "https://component-otapc-eu.allawnos.com/update/v3",
                    PubKey = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAh8/EThsK3f0WyyPgrtXb/D0Xni6UZNppaQHUqHWo976cybl92VxmehE0ISObnxERaOtrlYmTPIxkVC9MMueDvTwZ1l0KxevZVKU0sJRxNR9AFcw6D7k9fPzzpNJmhSlhpNbt3BEepdgibdRZbacF3NWy3ejOYWHgxC+I/Vj1v7QU5gD+1OhgWeRDcwuV4nGY1ln2lvkRj8EiJYXfkSq/wUI5AvPdNXdEqwou4FBcf6mD84G8pKDyNTQwwuk9lvFlcq4mRqgYaFg9DAgpDgqVK4NTJWM7tQS1GZuRA6PhupfDqnQExyBFhzCefHkEhcFywNyxlPe953NWLFWwbGvFKwIDAQAB",
                    Negotiation = "1615897067573"
                }
            },
            {
                "GL", new OplusServerSpec {
                    Code = "GL",
                    Url = "https://component-otapc-sg.allawnos.com/update/v3",
                    PubKey = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAkA980wxi+eTGcFDiw2I6RrUeO4jL/Aj3Yw4dNuW7tYt+O1sRTHgrzxPD9SrOqzz7G0KgoSfdFHe3JVLPN+U1waK+T0HfLusVJshDaMrMiQFDUiKajb+QKr+bXQhVofH74fjat+oRJ8vjXARSpFk4/41x5j1Bt/2bHoqtdGPcUizZ4whMwzap+hzVlZgs7BNfepo24PWPRujsN3uopl+8u4HFpQDlQl7GdqDYDj2zNOHdFQI2UpSf0aIeKCKOpSKF72KDEESpJVQsqO4nxMwEi2jMujQeCHyTCjBZ+W35RzwT9+0pyZv8FB3c7FYY9FdF/+lvfax5mvFEBd9jO+dpMQIDAQAB",
                    Negotiation = "1615895993238"
                }
            },
            {
                "IN", new OplusServerSpec {
                    Code = "IN",
                    Url = "https://component-otapc-in.allawnos.com/update/v3",
                    PubKey = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAwYtghkzeStC9YvAwOQmWylbp74Tj8hhi3f9IlK7A/CWrGbLgzz/BeKxNb45zBN8pgaaEOwAJ1qZQV5G4nProWCPOP1ro1PkemFJvw/vzOOT5uN0ADnHDzZkZXCU/knxqUSfLcwQlHXsYhNsAm7uOKjY9YXF4zWzYN0eFPkML3Pj/zg7hl/ov9clB2VeyI1/blMHFfcNA/fvqDTENXcNBIhgJvXiCpLcZqp+aLZPC5AwY/sCb3j5jTWer0Rk0ZjQBZE1AncwYvUx4mA65U59cWpTyl4c47J29MsQ66hqWv6eBHlDNZSEsQpHePUqgsf7lmO5Wd7teB8ugQki2oz1Y5QIDAQAB",
                    Negotiation = "1615896309308"
                }
            },
            {
                "CN", new OplusServerSpec {
                    Code = "CN",
                    Url = "https://component-otapc-cn.allawntech.com/update/v3",
                    PubKey = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEApXYGXQpNL7gmMzzvajHaoZIHQQvBc2cOEhJc7/tsaO4sT0unoQnwQKfNQCuv7qC1Nu32eCLuewe9LSYhDXr9KSBWjOcCFXVXteLO9WCaAh5hwnUoP/5/Wz0jJwBA+yqs3AaGLA9wJ0+B2lB1vLE4FZNE7exUfwUc03fJxHG9nCLKjIZlrnAAHjRCd8mpnADwfkCEIPIGhnwq7pdkbamZcoZfZud1+fPsELviB9u447C6bKnTU4AaMcR9Y2/uI6TJUTcgyCp+ilgU0JxemrSIPFk3jbCbzamQ6Shkw/jDRzYoXpBRg/2QDkbq+j3ljInu0RHDfOeXf3VBfHSnQ66HCwIDAQAB",
                    Negotiation = "1615879139745"
                }
            }
        };

        private static readonly OplusRegionProbe[] RegionProbes = new[] {
            new OplusRegionProbe { Region = "VN",  Nv = "NV3C", Carrier = "00111100", Server = "GL" },
            new OplusRegionProbe { Region = "GLO", Nv = "NVA7", Carrier = "00011011", Server = "GL" },
            new OplusRegionProbe { Region = "EU",  Nv = "NV44", Carrier = "01000100", Server = "EU" },
            new OplusRegionProbe { Region = "IN",  Nv = "NV1B", Carrier = "00011011", Server = "IN" },
            new OplusRegionProbe { Region = "ID",  Nv = "NV33", Carrier = "00110011", Server = "GL" },
            new OplusRegionProbe { Region = "SEA", Nv = "NV37", Carrier = "00110111", Server = "GL" },
            new OplusRegionProbe { Region = "CN",  Nv = "NV97", Carrier = "10010111", Server = "CN" }
        };

        private static byte[] AesCtrTransform(byte[] key, byte[] iv, byte[] input)
        {
            byte[] output = new byte[input.Length];
            byte[] counter = new byte[16];
            Buffer.BlockCopy(iv, 0, counter, 0, 16);
            byte[] ks = new byte[16];
            using (Aes aes = Aes.Create())
            {
                aes.KeySize = key.Length * 8;
                aes.Key = key;
                aes.Mode = CipherMode.ECB;
                aes.Padding = PaddingMode.None;
                using (ICryptoTransform enc = aes.CreateEncryptor())
                {
                    for (int off = 0; off < input.Length; off += 16)
                    {
                        enc.TransformBlock(counter, 0, 16, ks, 0);
                        int n = Math.Min(16, input.Length - off);
                        for (int j = 0; j < n; j++) output[off + j] = (byte)(input[off + j] ^ ks[j]);
                        for (int k = 15; k >= 0; k--) { counter[k]++; if (counter[k] != 0) break; }
                    }
                }
            }
            return output;
        }

        private static int ReadAsnLen(byte[] d, ref int pos)
        {
            int b = d[pos++];
            if ((b & 0x80) == 0) return b;
            int n = b & 0x7F;
            int len = 0;
            for (int i = 0; i < n; i++) len = (len << 8) | d[pos++];
            return len;
        }

        private static RSAParameters ParseSpkiRsa(string b64)
        {
            byte[] d = Convert.FromBase64String(b64);
            int pos = 0;
            if (d[pos++] != 0x30) throw new Exception("Invalid SPKI outer sequence");
            ReadAsnLen(d, ref pos);
            if (d[pos++] != 0x30) throw new Exception("Invalid SPKI algorithm id");
            int algLen = ReadAsnLen(d, ref pos);
            pos += algLen;
            if (d[pos++] != 0x03) throw new Exception("Invalid SPKI bitstring");
            ReadAsnLen(d, ref pos);
            pos++;
            if (d[pos++] != 0x30) throw new Exception("Invalid RSA key sequence");
            ReadAsnLen(d, ref pos);
            if (d[pos++] != 0x02) throw new Exception("Invalid RSA modulus");
            int mLen = ReadAsnLen(d, ref pos);
            while (mLen > 0 && d[pos] == 0x00) { pos++; mLen--; }
            byte[] mod = new byte[mLen];
            Buffer.BlockCopy(d, pos, mod, 0, mLen);
            pos += mLen;
            if (d[pos++] != 0x02) throw new Exception("Invalid RSA exponent");
            int eLen = ReadAsnLen(d, ref pos);
            while (eLen > 0 && d[pos] == 0x00) { pos++; eLen--; }
            byte[] exp = new byte[eLen];
            Buffer.BlockCopy(d, pos, exp, 0, eLen);
            RSAParameters rp = new RSAParameters();
            rp.Modulus = mod;
            rp.Exponent = exp;
            return rp;
        }

        private static string ExtractOtaLetter(string otaVersionHint)
        {
            if (string.IsNullOrEmpty(otaVersionHint)) return "A";
            Match m = Regex.Match(otaVersionHint, @"_11\.([A-Z])\.", RegexOptions.IgnoreCase);
            if (m.Success) return m.Groups[1].Value.ToUpperInvariant();
            return "A";
        }

        private static Dictionary<string, object> QueryOplusV3(string model, OplusRegionProbe rp, string letter)
        {
            OplusServerSpec srv;
            if (!Servers.TryGetValue(rp.Server, out srv)) return null;
            string otaVer = model + rp.Nv + "_11." + letter + ".01_0001_100001010000";
            string prefix = model + rp.Nv + "_11." + letter;
            JavaScriptSerializer ser = new JavaScriptSerializer();
            ser.MaxJsonLength = 4 * 1024 * 1024;
            long now = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalMilliseconds;
            string devHash;
            using (SHA256 sha = SHA256.Create())
            {
                devHash = BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes("0"))).Replace("-", "").ToLowerInvariant();
            }

            Dictionary<string, object> body = new Dictionary<string, object>();
            body["language"] = srv.Code == "CN" ? "zh-CN" : "en-EN";
            body["romVersion"] = prefix;
            body["otaVersion"] = otaVer;
            body["androidVersion"] = "Android11.0";
            body["colorOSVersion"] = "ColorOS11";
            body["model"] = model;
            body["uRegion"] = srv.Code;
            body["trackRegion"] = srv.Code;
            body["imei"] = "000000000000000";
            body["imei1"] = "000000000000000";
            body["deviceId"] = devHash;
            body["productName"] = model;
            body["operator"] = "unknown";
            body["mode"] = "0";
            body["registrationId"] = "unknown";
            body["version"] = "3";
            body["type"] = "1";
            body["otaPrefix"] = prefix;
            body["isRealme"] = model.StartsWith("RMX", StringComparison.OrdinalIgnoreCase) ? "1" : "0";
            body["time"] = now.ToString();
            body["canCheckSelf"] = "0";
            body["gray"] = "0";
            body["reqMode"] = "manual";

            byte[] key = new byte[32];
            byte[] iv = new byte[16];
            using (RNGCryptoServiceProvider rng = new RNGCryptoServiceProvider()) { rng.GetBytes(key); rng.GetBytes(iv); }
            byte[] cipher = AesCtrTransform(key, iv, Encoding.UTF8.GetBytes(ser.Serialize(body)));
            string protKey;
            using (RSACryptoServiceProvider rsa = new RSACryptoServiceProvider())
            {
                rsa.ImportParameters(ParseSpkiRsa(srv.PubKey));
                protKey = Convert.ToBase64String(rsa.Encrypt(Encoding.UTF8.GetBytes(Convert.ToBase64String(key)), true));
            }
            string protHdr = ser.Serialize(new Dictionary<string, object> {
                { "SCENE_1", new Dictionary<string, object> {
                    { "protectedKey", protKey },
                    { "version", (now + 86400000L).ToString() },
                    { "negotiationVersion", srv.Negotiation }
                } }
            });
            string paramsJson = ser.Serialize(new Dictionary<string, object> {
                { "cipher", Convert.ToBase64String(cipher) },
                { "iv", Convert.ToBase64String(iv) }
            });
            byte[] postBytes = Encoding.UTF8.GetBytes(ser.Serialize(new Dictionary<string, object> { { "params", paramsJson } }));

            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(srv.Url);
            req.Method = "POST";
            req.ContentType = "application/json";
            req.Accept = "application/json";
            req.UserAgent = "NULL";
            req.Timeout = 8000;
            req.ReadWriteTimeout = 8000;
            req.Headers["language"] = (string)body["language"];
            req.Headers["romVersion"] = prefix;
            req.Headers["otaVersion"] = otaVer;
            req.Headers["androidVersion"] = "Android11.0";
            req.Headers["colorOSVersion"] = "ColorOS11";
            req.Headers["model"] = model;
            req.Headers["uRegion"] = srv.Code;
            req.Headers["trackRegion"] = srv.Code;
            req.Headers["imei"] = "000000000000000";
            req.Headers["imei1"] = "000000000000000";
            req.Headers["deviceId"] = devHash;
            req.Headers["infVersion"] = "1";
            req.Headers["operator"] = "unknown";
            req.Headers["nvCarrier"] = rp.Carrier;
            req.Headers["mode"] = "manual";
            req.Headers["channel"] = "pc";
            req.Headers["version"] = "2";
            req.Headers["protectedKey"] = protHdr;
            req.ContentLength = postBytes.Length;
            using (Stream st = req.GetRequestStream()) st.Write(postBytes, 0, postBytes.Length);
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
            {
                Dictionary<string, object> obj = ser.Deserialize<Dictionary<string, object>>(sr.ReadToEnd());
                if (obj == null || !obj.ContainsKey("responseCode") || Convert.ToInt32(obj["responseCode"]) != 200 || !obj.ContainsKey("body")) return null;
                Dictionary<string, object> wrapped = ser.Deserialize<Dictionary<string, object>>(Convert.ToString(obj["body"]));
                if (wrapped == null || !wrapped.ContainsKey("cipher") || !wrapped.ContainsKey("iv")) return null;
                byte[] dec = AesCtrTransform(key, Convert.FromBase64String(Convert.ToString(wrapped["iv"])), Convert.FromBase64String(Convert.ToString(wrapped["cipher"])));
                Dictionary<string, object> root = ser.Deserialize<Dictionary<string, object>>(Encoding.UTF8.GetString(dec));
                if (root == null) return null;
                if (root.ContainsKey("body") && root["body"] is Dictionary<string, object>) root = (Dictionary<string, object>)root["body"];
                if (root.ContainsKey("checkFailReason") && root["checkFailReason"] != null && !string.IsNullOrEmpty(Convert.ToString(root["checkFailReason"]))) return null;
                object[] comps = root.ContainsKey("components") ? (root["components"] as object[]) : null;
                if (comps == null && root.ContainsKey("components") && root["components"] is System.Collections.ArrayList)
                {
                    comps = ((System.Collections.ArrayList)root["components"]).ToArray();
                }
                if (comps == null || comps.Length == 0) return null;
                Dictionary<string, object> c0 = comps[0] as Dictionary<string, object>;
                if (c0 == null || !c0.ContainsKey("componentPackets")) return null;
                Dictionary<string, object> pk = c0["componentPackets"] as Dictionary<string, object>;
                if (pk == null) return null;
                string linkRaw = (pk.ContainsKey("manualUrl") && pk["manualUrl"] != null) ? Convert.ToString(pk["manualUrl"]) : (pk.ContainsKey("url") ? Convert.ToString(pk["url"]) : "");
                string link = Regex.Replace(linkRaw ?? "", @"\s+", "");
                if (string.IsNullOrEmpty(link)) return null;

                long sz = 0;
                if (pk.ContainsKey("size") && pk["size"] != null) long.TryParse(Convert.ToString(pk["size"]), out sz);
                string ver = (root.ContainsKey("realVersionName") && root["realVersionName"] != null) ? Convert.ToString(root["realVersionName"]) : (root.ContainsKey("versionName") ? Convert.ToString(root["versionName"]) : "");
                string ota = (root.ContainsKey("realOtaVersion") && root["realOtaVersion"] != null) ? Convert.ToString(root["realOtaVersion"]) : (root.ContainsKey("otaVersion") ? Convert.ToString(root["otaVersion"]) : "");

                Dictionary<string, object> item = new Dictionary<string, object>();
                item["region"] = rp.Region;
                item["regionLabel"] = MapRegionLabel(rp.Region);
                item["device"] = model;
                item["model"] = model;
                item["version"] = ver;
                item["otaVersion"] = ota;
                item["securityPatch"] = root.ContainsKey("securityPatch") ? Convert.ToString(root["securityPatch"] ?? "") : "";
                item["md5"] = pk.ContainsKey("md5") ? Convert.ToString(pk["md5"] ?? "") : "";
                item["sizeBytes"] = sz;
                item["size"] = sz > 0 ? FirmwareZipExtractor.FormatSize(sz) : "-";
                item["link"] = link;
                item["method"] = "OTA ZIP";
                return item;
            }
        }

        private static List<Dictionary<string, object>> FetchDanielSpringer(string model)
        {
            List<Dictionary<string, object>> list = new List<Dictionary<string, object>>();
            try
            {
                string url = "https://roms.danielspringer.at/api/ota.php?model=" + Uri.EscapeDataString(model) + "&latest=1";
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                req.Method = "GET";
                req.UserAgent = "TT-Mobile-Bridge/2.9";
                req.Timeout = 8000;
                req.ReadWriteTimeout = 8000;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (Stream st = resp.GetResponseStream())
                using (StreamReader sr = new StreamReader(st, Encoding.UTF8))
                {
                    string json = sr.ReadToEnd();
                    JavaScriptSerializer ser = new JavaScriptSerializer();
                    ser.MaxJsonLength = 8 * 1024 * 1024;
                    Dictionary<string, object> obj = ser.Deserialize<Dictionary<string, object>>(json);
                    if (obj != null && obj.ContainsKey("releases"))
                    {
                        object[] rels = obj["releases"] as object[];
                        if (rels == null && obj["releases"] is System.Collections.ArrayList)
                        {
                            rels = ((System.Collections.ArrayList)obj["releases"]).ToArray();
                        }
                        if (rels != null)
                        {
                            Dictionary<string, bool> seenReg = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
                            for (int i = 0; i < rels.Length; i++)
                            {
                                Dictionary<string, object> r = rels[i] as Dictionary<string, object>;
                                if (r == null) continue;
                                string reg = Convert.ToString(r.ContainsKey("region") ? r["region"] : "GLO").Trim().ToUpperInvariant();
                                if (string.IsNullOrEmpty(reg)) reg = "GLO";
                                if (seenReg.ContainsKey(reg)) continue;
                                seenReg[reg] = true;

                                string link = Convert.ToString(r.ContainsKey("source_url") ? r["source_url"] : "").Trim();
                                if (string.IsNullOrEmpty(link)) continue;

                                long sz = 0;
                                if (r.ContainsKey("size") && r["size"] != null) long.TryParse(Convert.ToString(r["size"]), out sz);

                                Dictionary<string, object> item = new Dictionary<string, object>();
                                item["region"] = reg;
                                item["regionLabel"] = MapRegionLabel(reg);
                                item["device"] = Convert.ToString(r.ContainsKey("device") ? r["device"] : model);
                                item["model"] = Convert.ToString(r.ContainsKey("model") ? r["model"] : model);
                                item["version"] = Convert.ToString(r.ContainsKey("version") ? r["version"] : "");
                                item["otaVersion"] = Convert.ToString(r.ContainsKey("ota_version") ? r["ota_version"] : "");
                                item["securityPatch"] = Convert.ToString(r.ContainsKey("security_patch") ? r["security_patch"] : "");
                                item["md5"] = Convert.ToString(r.ContainsKey("md5") ? r["md5"] : "");
                                item["sizeBytes"] = sz;
                                item["size"] = sz > 0 ? FirmwareZipExtractor.FormatSize(sz) : "-";
                                item["link"] = link;
                                item["method"] = "OTA ZIP";
                                list.Add(item);
                            }
                        }
                    }
                }
            }
            catch { }
            return list;
        }

        public List<Dictionary<string, object>> FindLatest(string modelRaw)
        {
            return FindLatest(modelRaw, "", "", false);
        }

        public List<Dictionary<string, object>> FindLatest(string modelRaw, string regionHint, string otaVersionHint, bool forceRefresh)
        {
            string model = (modelRaw ?? "").Trim().ToUpperInvariant();
            if (string.IsNullOrEmpty(model)) return new List<Dictionary<string, object>>();

            string letter = ExtractOtaLetter(otaVersionHint);
            string cacheKey = model + "|" + letter;
            if (!forceRefresh)
            {
                lock (_lock)
                {
                    DateTime ts;
                    List<Dictionary<string, object>> cached;
                    if (_cache.TryGetValue(cacheKey, out cached) && _cacheTime.TryGetValue(cacheKey, out ts))
                    {
                        if ((DateTime.UtcNow - ts).TotalMinutes < 10) return cached;
                    }
                }
            }

            bool looksCn = string.Equals((regionHint ?? "").Trim(), "CN", StringComparison.OrdinalIgnoreCase)
                || Regex.IsMatch(model, @"^(?:P[A-Z]{2}\d{3}|RMX\d{4}CN)$");

            List<Task<Dictionary<string, object>>> v3Tasks = new List<Task<Dictionary<string, object>>>();
            for (int i = 0; i < RegionProbes.Length; i++)
            {
                OplusRegionProbe rp = RegionProbes[i];
                if (rp.Region == "CN" && !looksCn) continue;
                v3Tasks.Add(Task.Run(delegate
                {
                    try
                    {
                        Dictionary<string, object> r = QueryOplusV3(model, rp, letter);
                        if (r == null && letter != "A") r = QueryOplusV3(model, rp, "A");
                        return r;
                    }
                    catch { return null; }
                }));
            }
            Task<List<Dictionary<string, object>>> dsTask = Task.Run(delegate { return FetchDanielSpringer(model); });

            try
            {
                List<Task> allWait = new List<Task>();
                for (int i = 0; i < v3Tasks.Count; i++) allWait.Add(v3Tasks[i]);
                allWait.Add(dsTask);
                Task.WaitAll(allWait.ToArray(), 11000);
            }
            catch { }

            List<Dictionary<string, object>> merged = new List<Dictionary<string, object>>();
            Dictionary<string, bool> seen = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);

            for (int i = 0; i < v3Tasks.Count; i++)
            {
                if (!v3Tasks[i].IsCompleted || v3Tasks[i].IsFaulted) continue;
                Dictionary<string, object> item = v3Tasks[i].Result;
                if (item == null) continue;
                string reg = Convert.ToString(item["region"]);
                if (!seen.ContainsKey(reg))
                {
                    seen[reg] = true;
                    merged.Add(item);
                }
            }

            if (dsTask.IsCompleted && !dsTask.IsFaulted && dsTask.Result != null)
            {
                List<Dictionary<string, object>> dsList = dsTask.Result;
                for (int i = 0; i < dsList.Count; i++)
                {
                    string reg = Convert.ToString(dsList[i]["region"]);
                    if (!seen.ContainsKey(reg))
                    {
                        seen[reg] = true;
                        merged.Add(dsList[i]);
                    }
                }
            }

            if (merged.Count > 0)
            {
                lock (_lock)
                {
                    _cache[cacheKey] = merged;
                    _cacheTime[cacheKey] = DateTime.UtcNow;
                }
            }
            return merged;
        }

        private static string MapRegionLabel(string code)
        {
            if (code == "VN" || code == "VIETNAM") return "Vietnam (VN)";
            if (code == "GLO" || code == "GLOBAL") return "Global (Quoc te)";
            if (code == "SEA") return "Dong Nam A (SEA)";
            if (code == "EU" || code == "EEA") return "Europe (EU)";
            if (code == "IN" || code == "INDIA") return "India (IN)";
            if (code == "CN" || code == "CHINA") return "China (Noi dia)";
            if (code == "ID") return "Indonesia (ID)";
            return code;
        }
    }

    public class VivoOtaCatalog
    {
        private sealed class VivoIndexItem
        {
            public string Region;
            public string Id;
            public string Name;
            public string Norm;
        }

        private readonly object _lock = new object();
        private List<VivoIndexItem> _index = null;
        private DateTime _indexTime = DateTime.MinValue;
        private readonly Dictionary<string, List<Dictionary<string, object>>> _cache = new Dictionary<string, List<Dictionary<string, object>>>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, DateTime> _cacheTime = new Dictionary<string, DateTime>(StringComparer.OrdinalIgnoreCase);

        private static string NormalizeName(string raw)
        {
            string s = (raw ?? "").Trim().ToUpperInvariant();
            s = Regex.Replace(s, @"\([^)]*\)", "");
            s = Regex.Replace(s, @"^(?:VIVO|IQOO)\s+", "");
            s = Regex.Replace(s, @"[^A-Z0-9]+", "");
            return s;
        }

        private static bool IsSafeVivoModelMatch(string queryNorm, string catalogNorm)
        {
            if (string.IsNullOrEmpty(queryNorm) || string.IsNullOrEmpty(catalogNorm)) return false;
            if (string.Equals(queryNorm, catalogNorm, StringComparison.OrdinalIgnoreCase)) return true;
            // Allow matching 5G/4G radio suffix ONLY if the other side has no conflicting 4G/5G suffix
            bool q5 = queryNorm.EndsWith("5G", StringComparison.OrdinalIgnoreCase);
            bool q4 = queryNorm.EndsWith("4G", StringComparison.OrdinalIgnoreCase);
            bool c5 = catalogNorm.EndsWith("5G", StringComparison.OrdinalIgnoreCase);
            bool c4 = catalogNorm.EndsWith("4G", StringComparison.OrdinalIgnoreCase);
            if ((q5 && c4) || (q4 && c5)) return false;
            string qBase = (q5 || q4) ? queryNorm.Substring(0, queryNorm.Length - 2) : queryNorm;
            string cBase = (c5 || c4) ? catalogNorm.Substring(0, catalogNorm.Length - 2) : catalogNorm;
            return !string.IsNullOrEmpty(qBase) && string.Equals(qBase, cBase, StringComparison.OrdinalIgnoreCase);
        }

        private static string ExtractPdBase(string raw)
        {
            if (string.IsNullOrEmpty(raw)) return "";
            Match m = Regex.Match(raw, @"PD\d{4}", RegexOptions.IgnoreCase);
            return m.Success ? m.Value.ToUpperInvariant() : "";
        }

        private static string FetchHtml(string url)
        {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = "GET";
            req.UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/130.0.0.0 Safari/537.36";
            req.Timeout = 10000;
            req.ReadWriteTimeout = 10000;
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
            {
                return sr.ReadToEnd();
            }
        }

        private List<VivoIndexItem> GetIndex(bool forceRefresh)
        {
            lock (_lock)
            {
                if (!forceRefresh && _index != null && _index.Count > 0 && (DateTime.UtcNow - _indexTime).TotalHours < 6)
                {
                    return _index;
                }
            }

            List<VivoIndexItem> fresh = new List<VivoIndexItem>();
            string[] regs = new[] { "VN", "IN" };
            for (int r = 0; r < regs.Length; r++)
            {
                string regCode = regs[r];
                string slug = regCode.ToLowerInvariant();
                try
                {
                    string html = FetchHtml("https://www.vivo.com/" + slug + "/support/system-update");
                    MatchCollection mc = Regex.Matches(html ?? "", @"<[^>]+data-id=[""'](\d+)[""'][^>]*>\s*([^<]{1,60})\s*<", RegexOptions.IgnoreCase);
                    Dictionary<string, bool> seenId = new Dictionary<string, bool>();
                    for (int i = 0; i < mc.Count; i++)
                    {
                        string pid = mc[i].Groups[1].Value.Trim();
                        string nm = mc[i].Groups[2].Value.Trim();
                        if (string.IsNullOrEmpty(pid) || string.IsNullOrEmpty(nm)) continue;
                        if (nm.IndexOf("Tất cả", StringComparison.OrdinalIgnoreCase) >= 0 || nm.IndexOf("Tat ca", StringComparison.OrdinalIgnoreCase) >= 0 || nm.StartsWith("All", StringComparison.OrdinalIgnoreCase)) continue;
                        if (seenId.ContainsKey(pid)) continue;
                        seenId[pid] = true;
                        VivoIndexItem it = new VivoIndexItem();
                        it.Region = regCode;
                        it.Id = pid;
                        it.Name = nm;
                        it.Norm = NormalizeName(nm);
                        if (!string.IsNullOrEmpty(it.Norm)) fresh.Add(it);
                    }
                }
                catch { }
            }

            if (fresh.Count > 0)
            {
                lock (_lock)
                {
                    _index = fresh;
                    _indexTime = DateTime.UtcNow;
                }
                return fresh;
            }
            lock (_lock)
            {
                return _index ?? new List<VivoIndexItem>();
            }
        }

        private static Dictionary<string, object> FetchPackageDetail(VivoIndexItem item)
        {
            try
            {
                string slug = item.Region.ToLowerInvariant();
                string html = FetchHtml("https://www.vivo.com/" + slug + "/support/upgradePackageData?id=" + Uri.EscapeDataString(item.Id));
                MatchCollection zc = Regex.Matches(html ?? "", @"https?://[^\s""'<>\\]+(?:vivoglobal\.com|vivo\.com)[^\s""'<>\\]*\.zip(?:\?[^\s""'<>\\]*)?", RegexOptions.IgnoreCase);
                string zipUrl = "";
                for (int i = 0; i < zc.Count; i++)
                {
                    string u = zc[i].Value;
                    if (u.IndexOf("vivo-Log_ACES_Profiles", StringComparison.OrdinalIgnoreCase) >= 0) continue;
                    if (u.IndexOf("/resource/", StringComparison.OrdinalIgnoreCase) >= 0) continue;
                    zipUrl = u;
                    break;
                }
                if (string.IsNullOrEmpty(zipUrl)) return null;

                string ver = "";
                Match mv = Regex.Match(html ?? "", @"PD\d{4}[A-Z0-9._-]+", RegexOptions.IgnoreCase);
                if (mv.Success) ver = mv.Value;
                if (string.IsNullOrEmpty(ver))
                {
                    Match mz = Regex.Match(zipUrl, @"(PD\d{4}[A-Z0-9._-]+?)(?:-update|\.zip)", RegexOptions.IgnoreCase);
                    if (mz.Success) ver = mz.Groups[1].Value;
                }

                string sizeTxt = "-";
                Match ms = Regex.Match(html ?? "", @"(\d+(?:\.\d+)?\s*[GM]B)", RegexOptions.IgnoreCase);
                if (ms.Success) sizeTxt = ms.Groups[1].Value.ToUpperInvariant();

                Dictionary<string, object> dict = new Dictionary<string, object>();
                dict["region"] = item.Region;
                dict["regionLabel"] = item.Region == "VN" ? "Vietnam (VN)" : "India (IN)";
                dict["device"] = item.Name;
                dict["model"] = item.Name;
                dict["version"] = string.IsNullOrEmpty(ver) ? (item.Name + " OTA") : ver;
                dict["otaVersion"] = ver;
                dict["securityPatch"] = "";
                dict["md5"] = "";
                dict["sizeBytes"] = 0L;
                dict["size"] = sizeTxt;
                dict["link"] = zipUrl;
                dict["method"] = "OTA ZIP";
                return dict;
            }
            catch
            {
                return null;
            }
        }

        public List<Dictionary<string, object>> FindLatest(string modelRaw, string marketNameRaw, string regionHint, bool forceRefresh)
        {
            string nModel = NormalizeName(modelRaw);
            string nMkt = NormalizeName(marketNameRaw);
            if (string.IsNullOrEmpty(nModel) && string.IsNullOrEmpty(nMkt)) return new List<Dictionary<string, object>>();

            string cacheKey = nModel + "|" + nMkt;
            if (!forceRefresh)
            {
                lock (_lock)
                {
                    DateTime ts;
                    List<Dictionary<string, object>> cached;
                    if (_cache.TryGetValue(cacheKey, out cached) && _cacheTime.TryGetValue(cacheKey, out ts))
                    {
                        if ((DateTime.UtcNow - ts).TotalMinutes < 20) return cached;
                    }
                }
            }

            List<VivoIndexItem> idx = GetIndex(forceRefresh);
            Dictionary<string, VivoIndexItem> bestByRegion = new Dictionary<string, VivoIndexItem>(StringComparer.OrdinalIgnoreCase);
            string[] candidates = (!string.IsNullOrEmpty(nMkt) && nMkt != nModel) ? new[] { nMkt, nModel } : new[] { string.IsNullOrEmpty(nMkt) ? nModel : nMkt };

            for (int c = 0; c < candidates.Length; c++)
            {
                string cand = candidates[c];
                if (string.IsNullOrEmpty(cand)) continue;
                for (int i = 0; i < idx.Count; i++)
                {
                    if (bestByRegion.ContainsKey(idx[i].Region)) continue;
                    if (string.Equals(idx[i].Norm, cand, StringComparison.OrdinalIgnoreCase))
                    {
                        bestByRegion[idx[i].Region] = idx[i];
                    }
                }
            }
            if (bestByRegion.Count == 0)
            {
                for (int c = 0; c < candidates.Length; c++)
                {
                    string cand = candidates[c];
                    if (string.IsNullOrEmpty(cand) || cand.Length < 2) continue;
                    for (int i = 0; i < idx.Count; i++)
                    {
                        if (bestByRegion.ContainsKey(idx[i].Region)) continue;
                        if (IsSafeVivoModelMatch(cand, idx[i].Norm))
                        {
                            bestByRegion[idx[i].Region] = idx[i];
                        }
                    }
                }
            }

            string expectedPd = ExtractPdBase(modelRaw);
            List<Dictionary<string, object>> results = new List<Dictionary<string, object>>();
            string[] regOrder = new[] { "VN", "IN" };
            for (int i = 0; i < regOrder.Length; i++)
            {
                VivoIndexItem matched;
                if (!bestByRegion.TryGetValue(regOrder[i], out matched)) continue;
                Dictionary<string, object> pkg = FetchPackageDetail(matched);
                if (pkg == null) continue;
                if (!string.IsNullOrEmpty(expectedPd))
                {
                    string pkgPd = ExtractPdBase(Convert.ToString(pkg.ContainsKey("otaVersion") ? pkg["otaVersion"] : "") + " " + Convert.ToString(pkg.ContainsKey("link") ? pkg["link"] : ""));
                    if (!string.IsNullOrEmpty(pkgPd) && !string.Equals(expectedPd, pkgPd, StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }
                }
                results.Add(pkg);
            }

            if (results.Count > 0)
            {
                lock (_lock)
                {
                    _cache[cacheKey] = results;
                    _cacheTime[cacheKey] = DateTime.UtcNow;
                }
            }
            return results;
        }
    }

    public class HonorUpdateAppInspector
    {
        private static int ReadExact(Stream st, byte[] buf, int offset, int count)
        {
            int tot = 0;
            while (tot < count)
            {
                int n = st.Read(buf, offset + tot, count - tot);
                if (n <= 0) break;
                tot += n;
            }
            return tot;
        }

        private static bool SkipBytes(Stream st, long count)
        {
            if (count <= 0) return true;
            if (st.CanSeek)
            {
                st.Seek(count, SeekOrigin.Current);
                return true;
            }
            byte[] tmp = new byte[65536];
            long rem = count;
            while (rem > 0)
            {
                int toRead = rem > tmp.Length ? tmp.Length : (int)rem;
                int nr = st.Read(tmp, 0, toRead);
                if (nr <= 0) return false;
                rem -= nr;
            }
            return true;
        }

        public static Dictionary<string, object> InspectStream(Stream st, long maxScanBytes)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["valid"] = false;
            res["entryCount"] = 0;
            res["partitions"] = new string[0];
            res["totalBytes"] = 0L;
            res["error"] = "";

            List<string> parts = new List<string>();
            byte[] hdr = new byte[92];
            long scanned = 0;
            int count = 0;

            try
            {
                // Skip optional leading zero padding up to 512 bytes if present
                int firstRead = ReadExact(st, hdr, 0, 92);
                if (firstRead < 92)
                {
                    res["error"] = "File qua nho, khong du header UPDATE.APP.";
                    return res;
                }
                while (true)
                {
                    if (hdr[0] != 0x55 || hdr[1] != 0xAA || hdr[2] != 0x5A || hdr[3] != 0xA5)
                    {
                        if (count == 0) res["error"] = "Khong thay chu ky UPDATE.APP (55 AA 5A A5).";
                        break;
                    }
                    uint headerLen = BitConverter.ToUInt32(hdr, 4);
                    uint dataLen = BitConverter.ToUInt32(hdr, 24);
                    if (headerLen < 92 || headerLen > 1048576)
                    {
                        if (count == 0) res["error"] = "Header UPDATE.APP khong hop le.";
                        break;
                    }

                    StringBuilder sb = new StringBuilder();
                    for (int i = 60; i < 76; i++)
                    {
                        if (hdr[i] == 0) break;
                        if (hdr[i] >= 32 && hdr[i] <= 126) sb.Append((char)hdr[i]);
                    }
                    string partName = sb.ToString().Trim();
                    if (!string.IsNullOrEmpty(partName)) parts.Add(partName);
                    count++;

                    long extraHeader = (long)headerLen - 92L;
                    long totalModule = (long)headerLen + (long)dataLen;
                    long pad = (4L - (totalModule % 4L)) % 4L;
                    long toSkip = extraHeader + (long)dataLen + pad;
                    scanned += 92L + toSkip;

                    if (maxScanBytes > 0 && scanned > maxScanBytes) break;
                    if (!SkipBytes(st, toSkip)) break;

                    int nr = ReadExact(st, hdr, 0, 92);
                    if (nr < 92) break;
                }
            }
            catch (Exception ex)
            {
                if (count == 0) res["error"] = ex.Message;
            }

            if (count > 0)
            {
                res["valid"] = true;
                res["entryCount"] = count;
                res["partitions"] = parts.ToArray();
                res["totalBytes"] = scanned;
            }
            return res;
        }

        public static Dictionary<string, object> InspectFile(string filePath)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["valid"] = false;
            res["entryCount"] = 0;
            res["partitions"] = new string[0];
            res["innerEntry"] = "";
            res["companionZips"] = new string[0];
            res["error"] = "";

            if (string.IsNullOrEmpty(filePath) || !File.Exists(filePath))
            {
                res["error"] = "Khong tim thay file.";
                return res;
            }

            try
            {
                if (filePath.EndsWith(".app", StringComparison.OrdinalIgnoreCase))
                {
                    using (FileStream fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read))
                    {
                        Dictionary<string, object> sRes = InspectStream(fs, 0);
                        sRes["innerEntry"] = Path.GetFileName(filePath);
                        sRes["companionZips"] = new string[0];
                        return sRes;
                    }
                }
                if (filePath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                {
                    using (ZipArchive za = ZipFile.OpenRead(filePath))
                    {
                        ZipArchiveEntry appEntry = null;
                        List<string> subZips = new List<string>();
                        for (int i = 0; i < za.Entries.Count; i++)
                        {
                            ZipArchiveEntry e = za.Entries[i];
                            if (string.IsNullOrEmpty(e.Name)) continue;
                            string norm = e.FullName.Replace('\\', '/');
                            if (e.Name.Equals("UPDATE.APP", StringComparison.OrdinalIgnoreCase))
                            {
                                if (appEntry == null || norm.ToLowerInvariant().Contains("dload/update.app")) appEntry = e;
                            }
                            else if (e.Name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase) && norm.ToLowerInvariant().Contains("dload"))
                            {
                                subZips.Add(norm);
                            }
                        }
                        if (appEntry == null)
                        {
                            res["error"] = "Trong file .zip khong co UPDATE.APP.";
                            return res;
                        }
                        using (Stream es = appEntry.Open())
                        {
                            // For compressed ZIP streams, inspect magic + initial partitions within 24MB budget for speed
                            Dictionary<string, object> sRes = InspectStream(es, 24L * 1024L * 1024L);
                            sRes["innerEntry"] = appEntry.FullName;
                            sRes["companionZips"] = subZips.ToArray();
                            sRes["totalBytes"] = appEntry.Length;
                            return sRes;
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                res["error"] = ex.Message;
            }
            return res;
        }
    }

    public class OemPackageInspector
    {
        public static Dictionary<string, object> Inspect(string brand, string filePath)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["kind"] = "unknown";
            res["label"] = "Goi ROM";
            res["summary"] = "";
            res["requiresAuth"] = false;
            res["updateAppValid"] = false;
            res["partitions"] = new string[0];
            res["innerUpdateApp"] = "";

            if (string.IsNullOrEmpty(filePath) || !File.Exists(filePath))
            {
                res["summary"] = "File khong ton tai tren PC.";
                return res;
            }

            string low = filePath.ToLowerInvariant();
            string br = (brand ?? "").Trim().ToLowerInvariant();
            FileInfo fi = new FileInfo(filePath);
            res["ok"] = true;
            res["size"] = fi.Length;
            res["sizeText"] = FirmwareZipExtractor.FormatSize(fi.Length);

            if (low.EndsWith(".ofp") || low.EndsWith(".ops"))
            {
                res["kind"] = "auth_factory";
                res["requiresAuth"] = true;
                res["label"] = "Factory ROM (.ofp/.ops · Can Auth)";
                res["summary"] = "Goi ROM ma hoa cho che do 9008 / MTK BROM — can tai khoan Auth hoac Tool chuyen dung.";
                return res;
            }
            if (low.EndsWith(".ozip"))
            {
                res["kind"] = "ota_sideload";
                res["label"] = "OTA Recovery (.ozip)";
                res["summary"] = "Goi cap nhat ColorOS / RealmeUI — nap qua Recovery ADB Sideload hoac chep bo nho may.";
                return res;
            }
            if (low.EndsWith(".bat"))
            {
                res["kind"] = "fastboot_script";
                res["label"] = "Fastboot Script (.bat)";
                res["summary"] = "Kich ban nap qua Fastboot USB (yeu cau Bootloader da Unlock).";
                return res;
            }
            if (low.EndsWith(".app"))
            {
                Dictionary<string, object> uRes = HonorUpdateAppInspector.InspectFile(filePath);
                bool valid = uRes.ContainsKey("valid") && Convert.ToBoolean(uRes["valid"]);
                res["kind"] = "honor_dload";
                res["updateAppValid"] = valid;
                res["partitions"] = uRes["partitions"];
                res["innerUpdateApp"] = Convert.ToString(uRes["innerEntry"] ?? "");
                res["label"] = valid ? "Honor UPDATE.APP (Chuan 55 AA 5A A5)" : "Honor UPDATE.APP";
                res["summary"] = valid
                    ? string.Format("Da xac thuc {0} phan vung trong UPDATE.APP — san sang chep vao USB OTG (dload).", uRes["entryCount"])
                    : ("Loi UPDATE.APP: " + Convert.ToString(uRes["error"] ?? ""));
                return res;
            }
            if (low.EndsWith(".zip"))
            {
                if (br == "honor")
                {
                    Dictionary<string, object> uRes = HonorUpdateAppInspector.InspectFile(filePath);
                    if (uRes.ContainsKey("valid") && Convert.ToBoolean(uRes["valid"]))
                    {
                        res["kind"] = "honor_dload";
                        res["updateAppValid"] = true;
                        res["partitions"] = uRes["partitions"];
                        res["innerUpdateApp"] = Convert.ToString(uRes["innerEntry"] ?? "");
                        res["label"] = "Honor dload ZIP (chua UPDATE.APP)";
                        res["summary"] = string.Format("Chua {0} ({1}) — tu dong giai nen dload/ ra USB OTG.", res["innerUpdateApp"], res["sizeText"]);
                        return res;
                    }
                }
                try
                {
                    using (ZipArchive za = ZipFile.OpenRead(filePath))
                    {
                        bool hasBat = false, hasAndroidInfo = false, hasImgs = false, hasOta = false;
                        for (int i = 0; i < za.Entries.Count; i++)
                        {
                            string n = za.Entries[i].FullName.ToLowerInvariant();
                            if (n.EndsWith(".bat") && n.Contains("flash")) hasBat = true;
                            else if (n.EndsWith("android-info.txt")) hasAndroidInfo = true;
                            else if (n.EndsWith("payload.bin") || n.Contains("meta-inf/com/google/android/update-binary")) hasOta = true;
                            else if (n.EndsWith(".img")) hasImgs = true;
                        }
                        if (hasBat)
                        {
                            res["kind"] = "fastboot_script";
                            res["label"] = "Fastboot ROM ZIP (.bat)";
                            res["summary"] = "Goi Fastboot co kich ban .bat (can Unlock Bootloader).";
                            return res;
                        }
                        if (hasAndroidInfo)
                        {
                            res["kind"] = "fastboot_update";
                            res["label"] = "Fastboot Update ZIP (android-info)";
                            res["summary"] = "Goi Fastboot update chuan (can Unlock Bootloader).";
                            return res;
                        }
                        if (hasOta)
                        {
                            res["kind"] = "ota_sideload";
                            res["label"] = "Official OTA Package (.zip)";
                            res["summary"] = "Goi OTA chinh hang (ho tro Recovery Sideload / Local Update ngay ca khi khoa BL).";
                            return res;
                        }
                        if (hasImgs)
                        {
                            res["kind"] = "fastboot_images";
                            res["label"] = "Fastboot Images ZIP (.img)";
                            res["summary"] = "Goi chua cac phan vung .img nap qua Fastboot (can Unlock Bootloader).";
                            return res;
                        }
                    }
                }
                catch { }
                res["kind"] = "ota_sideload";
                res["label"] = "OTA ZIP (" + res["sizeText"] + ")";
                res["summary"] = "Goi ROM .zip — san sang nap qua Recovery / OTA Push.";
            }
            return res;
        }
    }

    public class BridgeServer
    {
        private readonly int _port;
        private readonly string _baseDir;
        private readonly string _toolsDir;
        private readonly string _sharedToolsDir;
        private readonly string _fwDir;
        private readonly string _workDir;
        private readonly string _downloadsDir;
        private readonly string _logPath;
        private string _customSaveDir = "";
        private readonly object _logLock = new object();
        private readonly object _comLock = new object();
        private string _lastDvifPort = "";
        private DateTime _lastDvifTime = DateTime.MinValue;
        private Dictionary<string, string> _lastDvifMap = null;
        private readonly JavaScriptSerializer _json = new JavaScriptSerializer();
        private readonly object _flashLock = new object();
        private FlashJobState _flash = new FlashJobState();
        private readonly object _dlLock = new object();
        private DownloadJobState _dl = new DownloadJobState();
        private readonly object _miFlashLock = new object();
        private FlashJobState _miFlash = new FlashJobState();
        private readonly object _miDlLock = new object();
        private DownloadJobState _miDl = new DownloadJobState();
        private XiaomiFirmwareCatalog _miCatalog = null;
        private readonly OplusOtaCatalog _oplusCatalog = new OplusOtaCatalog();
        private readonly VivoOtaCatalog _vivoCatalog = new VivoOtaCatalog();
        private readonly object _oemFlashLock = new object();
        private FlashJobState _oemFlash = new FlashJobState();
        private readonly object _oemDlLock = new object();
        private DownloadJobState _oemDl = new DownloadJobState();
        private readonly object _setupLock = new object();
        private bool _setupRunning = false;
        private string _setupStatus = "idle";
        public const string BRIDGE_VERSION = "2.10.2";
        private const string BRIDGE_MANIFEST_URL = "https://dangquoctai92-cloud.github.io/tt-mobile/bridge/version.json";
        private const string IOS_TOOLS_URL = "https://github.com/jrjr/libimobiledevice-windows/releases/download/v20261213-74585f8/libimobile-suite-latest_w64.zip";
        private const string IOS_TOOLS_SHA256 = "7a2909a079e157439b6e89200a82befe39e6d10564a236f246baa8531dee071f";
        private readonly object _backupLock = new object();
        private BackupJobState _backup = new BackupJobState();
        private readonly object _iosSetupLock = new object();
        private bool _iosSetupRunning = false;
        private string _iosSetupStatus = "idle";
        private string _iosSetupMsg = "";
        private string _backupConfigPath = "";
        private string _backupRootDir = "";
        private int _backupRetentionDays = 14;
        private readonly object _drvSetupLock = new object();
        private bool _drvSetupRunning = false;
        private string _drvSetupStatus = "idle";
        private string _drvSetupBrand = "";
        private string _drvSetupMsg = "";
        private readonly object _selfUpdLock = new object();
        private bool _selfUpdRunning = false;
        private string _selfUpdStatus = "idle";
        private string _selfUpdMsg = "";
        private string _selfUpdTarget = "";
        private NotifyIcon _trayIcon = null;
        private readonly object _infVidLock = new object();
        private DateTime _infVidCacheTime = DateTime.MinValue;
        private string _infVidText = "";
        private readonly object _drvCacheLock = new object();
        private DateTime _drvCacheTime = DateTime.MinValue;
        private Dictionary<string, object> _drvCache = null;
        private TcpListener _listener;
        private volatile bool _stopping = false;

        public BridgeServer(int port, string baseDir)
        {
            _port = port;
            _baseDir = baseDir;
            _toolsDir = Path.Combine(baseDir, "tools");
            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            _sharedToolsDir = string.IsNullOrEmpty(localApp) ? _toolsDir : Path.Combine(localApp, @"TT-Mobile-Bridge\tools");
            try { if (!Directory.Exists(_sharedToolsDir)) Directory.CreateDirectory(_sharedToolsDir); } catch { }
            _fwDir = Path.Combine(baseDir, "Firmware");
            _workDir = string.IsNullOrEmpty(localApp) ? Path.Combine(baseDir, "work") : Path.Combine(localApp, @"TT-Mobile-Bridge\work");
            try { if (!Directory.Exists(_workDir)) Directory.CreateDirectory(_workDir); } catch { }
            string miCacheDir = string.IsNullOrEmpty(localApp) ? Path.Combine(baseDir, "cache") : Path.Combine(localApp, @"TT-Mobile-Bridge\cache");
            _miCatalog = new XiaomiFirmwareCatalog(miCacheDir);
            _logPath = Path.Combine(baseDir, "bridge.log");
            string prof = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            _downloadsDir = string.IsNullOrEmpty(prof) ? _fwDir : Path.Combine(prof, "Downloads");
            _json.MaxJsonLength = 8 * 1024 * 1024;
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | SecurityProtocolType.Tls11 | SecurityProtocolType.Tls;
            InitBackupConfig(localApp);
        }

        private void LogLine(string msg)
        {
            string line = "[" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "] " + msg;
            try { Console.WriteLine(line); } catch { }
            lock (_logLock)
            {
                try
                {
                    if (File.Exists(_logPath) && new FileInfo(_logPath).Length > 524288)
                    {
                        File.WriteAllText(_logPath, line + Environment.NewLine, Encoding.UTF8);
                    }
                    else
                    {
                        File.AppendAllText(_logPath, line + Environment.NewLine, Encoding.UTF8);
                    }
                }
                catch { }
            }
        }

        private void TryStopPreviousInstance()
        {
            try
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create("http://127.0.0.1:" + _port + "/api/shutdown");
                req.Method = "POST";
                req.ContentLength = 0;
                req.Timeout = 450;
                req.ReadWriteTimeout = 450;
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                {
                }
                Thread.Sleep(350);
            }
            catch { }
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetHandleInformation(IntPtr hObject, uint dwMask, uint dwFlags);

        [DllImport("kernel32.dll")]
        private static extern uint GetCurrentThreadId();

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

        [DllImport("user32.dll")]
        private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool BringWindowToTop(IntPtr hWnd);

        private Form CreateForegroundDialogOwner()
        {
            Form owner = new Form();
            owner.FormBorderStyle = FormBorderStyle.None;
            owner.StartPosition = FormStartPosition.CenterScreen;
            owner.Size = new Size(1, 1);
            owner.TopMost = true;
            owner.ShowInTaskbar = true;
            owner.Opacity = 0.01;
            owner.Text = "T&T Mobile";
            owner.Show();

            IntPtr fg = GetForegroundWindow();
            uint curTid = GetCurrentThreadId();
            uint dummyPid;
            uint fgTid = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out dummyPid) : 0;
            bool attached = false;
            try
            {
                if (fgTid != 0 && fgTid != curTid)
                {
                    attached = AttachThreadInput(curTid, fgTid, true);
                }
                SetForegroundWindow(owner.Handle);
                BringWindowToTop(owner.Handle);
                owner.Activate();
            }
            catch { }
            finally
            {
                if (attached)
                {
                    try { AttachThreadInput(curTid, fgTid, false); } catch { }
                }
            }
            return owner;
        }

        private const uint HANDLE_FLAG_INHERIT = 1;

        private void DisableHandleInheritance(Socket s)
        {
            if (s == null) return;
            try
            {
                SetHandleInformation(s.Handle, HANDLE_FLAG_INHERIT, 0);
            }
            catch { }
        }

        private bool TryBindListener()
        {
            TcpListener next = new TcpListener(IPAddress.Loopback, _port);
            try
            {
                next.Start();
                DisableHandleInheritance(next.Server);
                _listener = next;
                return true;
            }
            catch
            {
                try { next.Stop(); } catch { }
                throw;
            }
        }

        private void KillPreviousBridgeProcesses()
        {
            int selfPid = Process.GetCurrentProcess().Id;
            try
            {
                ManagementObjectSearcher s = new ManagementObjectSearcher(
                    "SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name = 'powershell.exe'"
                );
                foreach (ManagementObject o in s.Get())
                {
                    try
                    {
                        int pid = Convert.ToInt32(o["ProcessId"]);
                        if (pid == selfPid) continue;
                        string cmd = Convert.ToString(o["CommandLine"] ?? "");
                        if (cmd.IndexOf("TT-Mobile-Bridge.ps1", StringComparison.OrdinalIgnoreCase) < 0) continue;
                        bool hasPortArg = Regex.IsMatch(cmd, @"-Port\s+\d+", RegexOptions.IgnoreCase);
                        bool matchesThisPort = (_port == 47890 && !hasPortArg) ||
                            Regex.IsMatch(cmd, @"-Port\s+" + _port + @"\b", RegexOptions.IgnoreCase);
                        if (!matchesThisPort) continue;
                        using (Process p = Process.GetProcessById(pid))
                        {
                            p.Kill();
                            p.WaitForExit(1500);
                        }
                    }
                    catch { }
                }
            }
            catch { }
        }

        private void KillStaleAdbDaemons()
        {
            try
            {
                Process[] adbs = Process.GetProcessesByName("adb");
                for (int i = 0; i < adbs.Length; i++)
                {
                    try
                    {
                        adbs[i].Kill();
                        adbs[i].WaitForExit(1500);
                    }
                    catch { }
                    finally
                    {
                        try { adbs[i].Dispose(); } catch { }
                    }
                }
            }
            catch { }
        }

        private void StartListenerWithRecovery()
        {
            try
            {
                TryBindListener();
                return;
            }
            catch (SocketException ex)
            {
                if (ex.ErrorCode != 10048) throw;
                LogLine("[WARN] Cong " + _port + " dang bi chiem, dang don tien trinh Bridge cu...");
                KillPreviousBridgeProcesses();
                Thread.Sleep(400);
            }

            try
            {
                TryBindListener();
                return;
            }
            catch (SocketException ex2)
            {
                if (ex2.ErrorCode != 10048) throw;
                LogLine("[WARN] Phat hien socket treo (co the do adb.exe tu ban cu giu cong " + _port + "), dang khoi dong lai adb daemon...");
                KillStaleAdbDaemons();
                Thread.Sleep(450);
            }

            TryBindListener();
        }

        public void StartBlocking()
        {
            TryStopPreviousInstance();
            StartListenerWithRecovery();
            MigrateExistingPlatformTools();
            ToolPaths tp = LocateTools();
            Dictionary<string, object> drvs = DetectDrivers();
            bool hasSamDrv = drvs.ContainsKey("samsungUsb") && (bool)drvs["samsungUsb"];
            LogLine("[OK] Bridge PC v" + BRIDGE_VERSION + " dang lang nghe tai: http://127.0.0.1:" + _port);
            LogLine("     Thu muc Firmware : " + _fwDir);
            LogLine("     Thu muc giai nen : " + _workDir);
            LogLine("     Thu muc Downloads: " + _downloadsDir);
            LogLine("     Driver Samsung   : " + (hasSamDrv ? "Da cai (" + Convert.ToString(drvs["samsungDetail"]) + ")" : "Chua cai (bam Cai Driver tren Web)"));
            LogLine("     Cong cu ADB      : " + (string.IsNullOrEmpty(tp.adbPath) ? "Chua co (bam 'Cai tu dong ADB' tren Web)" : tp.adbPath));
            LogLine("     Loi nap & Tai FW : Tich hop san (Odin/Loke + Smart FUS)");

            Task.Run(delegate {
                try
                {
                    for (int i = 0; i < 16; i++)
                    {
                        if (_stopping) return;
                        Thread.Sleep(500);
                    }
                    if (!_stopping && File.Exists(Path.Combine(_baseDir, "TT-Mobile-Bridge.ps1")) && !IsAnyJobBusy())
                    {
                        StartSelfUpdate(false, false);
                    }
                }
                catch { }
            });

            while (!_stopping)
            {
                try
                {
                    TcpClient client = _listener.AcceptTcpClient();
                    Task.Run(delegate { HandleClient(client); });
                }
                catch (SocketException)
                {
                    if (_stopping) break;
                }
                catch (Exception ex)
                {
                    LogLine("[WARN] Accept error: " + ex.Message);
                }
            }
        }

        private Icon CreateTrayIcon()
        {
            using (Bitmap bmp = new Bitmap(32, 32))
            using (Graphics g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.Clear(Color.Transparent);
                using (SolidBrush bg = new SolidBrush(Color.FromArgb(14, 21, 37)))
                {
                    g.FillEllipse(bg, 1, 1, 30, 30);
                }
                using (Pen ring = new Pen(Color.FromArgb(56, 189, 248), 2.2f))
                {
                    g.DrawEllipse(ring, 2, 2, 27, 27);
                }
                using (Font f = new Font("Segoe UI", 11.5f, FontStyle.Bold, GraphicsUnit.Pixel))
                using (SolidBrush fg = new SolidBrush(Color.FromArgb(240, 249, 255)))
                {
                    StringFormat sf = new StringFormat();
                    sf.Alignment = StringAlignment.Center;
                    sf.LineAlignment = StringAlignment.Center;
                    g.DrawString("TT", f, fg, new RectangleF(1, 2, 30, 29), sf);
                }
                return Icon.FromHandle(bmp.GetHicon());
            }
        }

        public void RunWithTray()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            NotifyIcon tray = new NotifyIcon();
            _trayIcon = tray;
            Icon ic = null;
            try { ic = CreateTrayIcon(); } catch { }
            tray.Icon = ic != null ? ic : SystemIcons.Application;
            tray.Text = "T&T Mobile Bridge PC v" + BRIDGE_VERSION + " (127.0.0.1:" + _port + ")";

            ContextMenu menu = new ContextMenu();
            MenuItem hdr = new MenuItem("T&T Mobile Bridge PC v" + BRIDGE_VERSION + " (\u0110ang ch\u1ea1y ng\u1ea7m)");
            hdr.Enabled = false;
            menu.MenuItems.Add(hdr);
            menu.MenuItems.Add("M\u1edf Web T&T Mobile", delegate {
                try { Process.Start("https://dangquoctai92-cloud.github.io/tt-mobile/"); } catch { }
            });
            menu.MenuItems.Add("M\u1edf th\u01b0 m\u1ee5c tools\\ (ADB / Fastboot)", delegate {
                try { Process.Start("explorer.exe", "\"" + (Directory.Exists(_sharedToolsDir) ? _sharedToolsDir : _toolsDir) + "\""); } catch { }
            });
            menu.MenuItems.Add("Xem nh\u1eadt k\u00fd (bridge.log)", delegate {
                try
                {
                    if (!File.Exists(_logPath)) LogLine("Khoi tao bridge.log");
                    Process.Start("notepad.exe", "\"" + _logPath + "\"");
                }
                catch { }
            });
            menu.MenuItems.Add("Ki\u1ec3m tra c\u1eadp nh\u1eadt Bridge PC", delegate {
                try { StartSelfUpdate(false, true); } catch { }
            });
            menu.MenuItems.Add("-");
            menu.MenuItems.Add("T\u1eaft Bridge PC", delegate {
                Stop();
                tray.Visible = false;
                tray.Dispose();
                Application.Exit();
            });

            tray.ContextMenu = menu;
            tray.DoubleClick += delegate {
                try { Process.Start("https://dangquoctai92-cloud.github.io/tt-mobile/"); } catch { }
            };
            Application.ApplicationExit += delegate {
                try { tray.Visible = false; tray.Dispose(); } catch { }
            };
            tray.Visible = true;
            try
            {
                tray.ShowBalloonTip(2500, "T&T Mobile Bridge PC", "\u0110ang ch\u1ea1y ng\u1ea7m — s\u1eb5n s\u00e0ng k\u1ebft n\u1ed1i Web & c\u00e1p USB!", ToolTipIcon.Info);
            }
            catch { }

            Task.Run(delegate {
                try
                {
                    StartBlocking();
                }
                catch (Exception ex)
                {
                    LogLine("[ERR] Khong the mo cong " + _port + ": " + ex.Message);
                    try
                    {
                        tray.Text = "T&T Bridge LOI CONG " + _port;
                        tray.ShowBalloonTip(5000, "T&T Mobile Bridge PC - L\u1ed7i c\u1ed5ng", "Kh\u00f4ng m\u1edf \u0111\u01b0\u1ee3c c\u1ed5ng 127.0.0.1:" + _port + ". Xem bridge.log!", ToolTipIcon.Error);
                    }
                    catch { }
                }
            });
            Application.Run();
        }

        public void Stop()
        {
            _stopping = true;
            try { if (_listener != null) _listener.Stop(); } catch { }
        }

        private string FindBinary(string fileName)
        {
            List<string> candidates = new List<string>();
            candidates.Add(Path.Combine(Path.Combine(_sharedToolsDir, "platform-tools"), fileName));
            candidates.Add(Path.Combine(_sharedToolsDir, fileName));
            candidates.Add(Path.Combine(Path.Combine(_toolsDir, "platform-tools"), fileName));
            candidates.Add(Path.Combine(_toolsDir, fileName));
            candidates.Add(Path.Combine(_baseDir, fileName));

            string localApp = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (!string.IsNullOrEmpty(localApp))
            {
                candidates.Add(Path.Combine(localApp, @"Android\Sdk\platform-tools\" + fileName));
            }
            candidates.Add(Path.Combine(@"C:\platform-tools", fileName));
            candidates.Add(Path.Combine(@"C:\adb", fileName));

            string envPath = Environment.GetEnvironmentVariable("PATH") ?? "";
            string[] pathParts = envPath.Split(';');
            for (int i = 0; i < pathParts.Length; i++)
            {
                string dir = (pathParts[i] ?? "").Trim();
                if (!string.IsNullOrEmpty(dir))
                {
                    try { candidates.Add(Path.Combine(dir, fileName)); } catch { }
                }
            }

            List<string> searchRoots = new List<string>();
            try
            {
                string p1 = Path.GetDirectoryName(_baseDir);
                if (!string.IsNullOrEmpty(p1))
                {
                    searchRoots.Add(p1);
                    string p2 = Path.GetDirectoryName(p1);
                    if (!string.IsNullOrEmpty(p2)) searchRoots.Add(p2);
                }
            }
            catch { }
            if (!string.IsNullOrEmpty(_downloadsDir)) searchRoots.Add(_downloadsDir);
            string prof = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (!string.IsNullOrEmpty(prof))
            {
                searchRoots.Add(Path.Combine(prof, "Desktop"));
                searchRoots.Add(Path.Combine(prof, @"OneDrive\Desktop"));
            }

            HashSet<string> seenRoots = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            for (int ri = 0; ri < searchRoots.Count; ri++)
            {
                string r = searchRoots[ri];
                if (string.IsNullOrEmpty(r) || !seenRoots.Add(r) || !Directory.Exists(r)) continue;
                try
                {
                    string[] subDirs = Directory.GetDirectories(r, "TT-Mobile-Bridge*");
                    for (int si = 0; si < subDirs.Length; si++)
                    {
                        string sd = subDirs[si];
                        candidates.Add(Path.Combine(sd, @"tools\platform-tools\" + fileName));
                        candidates.Add(Path.Combine(sd, @"TT-Mobile-Bridge\tools\platform-tools\" + fileName));
                        candidates.Add(Path.Combine(sd, @"tools\" + fileName));
                        candidates.Add(Path.Combine(sd, @"TT-Mobile-Bridge\tools\" + fileName));
                    }
                }
                catch { }
            }

            for (int i = 0; i < candidates.Count; i++)
            {
                try
                {
                    if (File.Exists(candidates[i])) return candidates[i];
                }
                catch { }
            }
            return "";
        }

        private void MigrateExistingPlatformTools()
        {
            try
            {
                string srcAuth = Path.Combine(_baseDir, "auth_param.dat");
                string dstAuth = Path.Combine(_sharedToolsDir, "auth_param.dat");
                if (File.Exists(srcAuth) && !File.Exists(dstAuth))
                {
                    Directory.CreateDirectory(_sharedToolsDir);
                    File.Copy(srcAuth, dstAuth, true);
                }
            }
            catch { }

            try
            {
                string destDir = Path.Combine(_sharedToolsDir, "platform-tools");
                string destAdb = Path.Combine(destDir, "adb.exe");
                if (File.Exists(destAdb)) return;

                string foundAdb = FindBinary("adb.exe");
                if (string.IsNullOrEmpty(foundAdb) || !File.Exists(foundAdb)) return;
                string srcDir = Path.GetDirectoryName(foundAdb);
                if (string.IsNullOrEmpty(srcDir) || srcDir.Equals(destDir, StringComparison.OrdinalIgnoreCase)) return;

                Directory.CreateDirectory(destDir);
                string[] allFiles = Directory.GetFiles(srcDir);
                for (int i = 0; i < allFiles.Length; i++)
                {
                    string fn = Path.GetFileName(allFiles[i]);
                    if (fn.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ||
                        fn.EndsWith(".dll", StringComparison.OrdinalIgnoreCase))
                    {
                        try
                        {
                            File.Copy(allFiles[i], Path.Combine(destDir, fn), true);
                        }
                        catch { }
                    }
                }
                if (File.Exists(destAdb))
                {
                    LogLine("[OK] Da luu co dinh ADB/Fastboot vao thu muc dung chung: " + destDir);
                }
            }
            catch { }
        }

        private ToolPaths LocateTools()
        {
            ToolPaths tp = new ToolPaths();
            tp.adbPath = FindBinary("adb.exe");
            tp.fastbootPath = FindBinary("fastboot.exe");
            tp.odin4Path = FindBinary("odin4.exe");
            if (string.IsNullOrEmpty(tp.odin4Path))
            {
                tp.odin4Path = FindBinary("odin4_cli.exe");
            }
            try
            {
                string[] odins = Directory.GetFiles(_toolsDir, "Odin3*.exe");
                if (odins.Length > 0) tp.odin3Path = odins[0];
            }
            catch { }
            tp.iosIdPath = FindIosBinary("idevice_id.exe");
            tp.iosInfoPath = FindIosBinary("ideviceinfo.exe");
            tp.iosPairPath = FindIosBinary("idevicepair.exe");
            tp.iosBackupPath = FindIosBinary("idevicebackup2.exe");
            return tp;
        }

        private static int FindHeaderEndBytes(byte[] buf, int len)
        {
            for (int i = 0; i <= len - 4; i++)
            {
                if (buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10) return i;
            }
            return -1;
        }

        private void HandleClient(TcpClient client)
        {
            using (client)
            {
                try
                {
                    DisableHandleInheritance(client.Client);
                    client.ReceiveTimeout = 10000;
                    client.SendTimeout = 15000;
                    NetworkStream ns = client.GetStream();
                    byte[] buf = new byte[65536];
                    int read = 0;
                    int headerEndBytes = -1;
                    while (read < buf.Length)
                    {
                        int n = ns.Read(buf, read, buf.Length - read);
                        if (n <= 0) break;
                        read += n;
                        headerEndBytes = FindHeaderEndBytes(buf, read);
                        if (headerEndBytes >= 0) break;
                    }
                    if (read <= 0) return;
                    if (headerEndBytes < 0) headerEndBytes = read;

                    string headText = Encoding.ASCII.GetString(buf, 0, headerEndBytes);
                    string[] lines = headText.Split(new[] { "\r\n" }, StringSplitOptions.None);
                    if (lines.Length == 0) return;

                    string[] reqParts = lines[0].Split(' ');
                    if (reqParts.Length < 2) return;
                    string method = reqParts[0].ToUpperInvariant();
                    string rawTarget = reqParts[1];

                    int contentLength = 0;
                    for (int i = 1; i < lines.Length; i++)
                    {
                        int colon = lines[i].IndexOf(':');
                        if (colon > 0)
                        {
                            string hn = lines[i].Substring(0, colon).Trim();
                            if (hn.Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
                            {
                                int.TryParse(lines[i].Substring(colon + 1).Trim(), out contentLength);
                            }
                        }
                    }

                    string bodyText = "";
                    int headerByteLen = headerEndBytes + 4;
                    if (contentLength > 0 && contentLength <= 2 * 1024 * 1024 && headerByteLen <= read)
                    {
                        using (MemoryStream msBody = new MemoryStream())
                        {
                            if (read > headerByteLen)
                            {
                                msBody.Write(buf, headerByteLen, read - headerByteLen);
                            }
                            while (msBody.Length < contentLength)
                            {
                                int n = ns.Read(buf, 0, buf.Length);
                                if (n <= 0) break;
                                msBody.Write(buf, 0, n);
                            }
                            bodyText = Encoding.UTF8.GetString(msBody.ToArray(), 0, (int)Math.Min(msBody.Length, contentLength));
                        }
                    }

                    if (method == "OPTIONS")
                    {
                        WriteHttpResponse(ns, 204, "No Content", "");
                        return;
                    }

                    string path = rawTarget;
                    string queryStr = "";
                    int qIdx = rawTarget.IndexOf('?');
                    if (qIdx >= 0)
                    {
                        path = rawTarget.Substring(0, qIdx);
                        queryStr = rawTarget.Substring(qIdx + 1);
                    }
                    Dictionary<string, string> query = ParseQuery(queryStr);
                    Dictionary<string, object> postBody = new Dictionary<string, object>();
                    if (!string.IsNullOrWhiteSpace(bodyText))
                    {
                        try
                        {
                            object parsed = _json.DeserializeObject(bodyText);
                            Dictionary<string, object> dict = parsed as Dictionary<string, object>;
                            if (dict != null) postBody = dict;
                        }
                        catch { }
                    }

                    object payload = RouteRequest(method, path, query, postBody);
                    string jsonOut = _json.Serialize(payload);
                    WriteHttpResponse(ns, 200, "OK", jsonOut);
                }
                catch (Exception ex)
                {
                    try
                    {
                        NetworkStream ns = client.GetStream();
                        Dictionary<string, object> errObj = new Dictionary<string, object>();
                        errObj["ok"] = false;
                        errObj["error"] = ex.Message;
                        WriteHttpResponse(ns, 500, "Internal Server Error", _json.Serialize(errObj));
                    }
                    catch { }
                }
            }
        }

        private void WriteHttpResponse(NetworkStream ns, int code, string reason, string body)
        {
            byte[] bodyBytes = string.IsNullOrEmpty(body) ? new byte[0] : Encoding.UTF8.GetBytes(body);
            StringBuilder sb = new StringBuilder();
            sb.AppendFormat("HTTP/1.1 {0} {1}\r\n", code, reason);
            sb.Append("Access-Control-Allow-Origin: *\r\n");
            sb.Append("Access-Control-Allow-Private-Network: true\r\n");
            sb.Append("Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n");
            sb.Append("Access-Control-Allow-Headers: Content-Type, Authorization, X-Requested-With, Access-Control-Request-Private-Network\r\n");
            sb.Append("Cache-Control: no-store\r\n");
            sb.Append("Content-Type: application/json; charset=utf-8\r\n");
            sb.AppendFormat("Content-Length: {0}\r\n", bodyBytes.Length);
            sb.Append("Connection: close\r\n\r\n");
            byte[] headBytes = Encoding.ASCII.GetBytes(sb.ToString());
            ns.Write(headBytes, 0, headBytes.Length);
            if (bodyBytes.Length > 0) ns.Write(bodyBytes, 0, bodyBytes.Length);
            ns.Flush();
        }

        private Dictionary<string, string> ParseQuery(string qs)
        {
            Dictionary<string, string> d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(qs)) return d;
            string[] pairs = qs.Split('&');
            for (int i = 0; i < pairs.Length; i++)
            {
                if (string.IsNullOrEmpty(pairs[i])) continue;
                int eq = pairs[i].IndexOf('=');
                if (eq >= 0)
                {
                    string k = Uri.UnescapeDataString(pairs[i].Substring(0, eq).Replace('+', ' '));
                    string v = Uri.UnescapeDataString(pairs[i].Substring(eq + 1).Replace('+', ' '));
                    d[k] = v;
                }
                else
                {
                    d[Uri.UnescapeDataString(pairs[i].Replace('+', ' '))] = "";
                }
            }
            return d;
        }

        private string GetStr(Dictionary<string, object> d, string key)
        {
            object v;
            if (d != null && d.TryGetValue(key, out v) && v != null) return Convert.ToString(v);
            return "";
        }

        private object RouteRequest(string method, string path, Dictionary<string, string> query, Dictionary<string, object> body)
        {
            if (path == "/health")
            {
                string refVal;
                bool forceDrv = query.TryGetValue("refresh", out refVal) && (refVal == "1" || string.Equals(refVal, "true", StringComparison.OrdinalIgnoreCase));
                return BuildHealth(forceDrv);
            }
            if (path == "/api/samsung/detect")
            {
                return DetectSamsung();
            }
            if (path == "/api/samsung/fw-check")
            {
                string model = query.ContainsKey("model") ? query["model"] : "";
                string csc = query.ContainsKey("csc") ? query["csc"] : "XXV";
                return CheckSamsungFw(model, csc);
            }
            if (path == "/api/samsung/local-fw")
            {
                string model = query.ContainsKey("model") ? query["model"] : "";
                string build = query.ContainsKey("build") ? query["build"] : "";
                string saveDir = query.ContainsKey("saveDir") ? query["saveDir"] : "";
                string exactPath = query.ContainsKey("path") ? query["path"] : "";
                return FindLocalFirmware(model, build, saveDir, exactPath);
            }
            if (path == "/api/samsung/pick-file" && method == "POST")
            {
                return PickFirmwareFile();
            }
            if (path == "/api/samsung/pick-save-path" && method == "POST")
            {
                return PickSaveLocation(GetStr(body, "suggestedName"));
            }
            if (path == "/api/samsung/download" && method == "POST")
            {
                string model = GetStr(body, "model");
                string csc = GetStr(body, "csc");
                string build = GetStr(body, "build");
                string saveDir = GetStr(body, "saveDir");
                string savePath = GetStr(body, "savePath");
                bool fallbackOnly = body.ContainsKey("fallbackOnly") && (body["fallbackOnly"] is bool) && (bool)body["fallbackOnly"];
                if (string.IsNullOrEmpty(csc)) csc = "XXV";
                string normModel = NormalizeModel(model);
                string cscUp = csc.ToUpperInvariant();
                string samfwUrl = string.Format("https://samfw.com/firmware/{0}/{1}", normModel, cscUp);

                string checkDir = saveDir;
                if (string.IsNullOrEmpty(checkDir) && !string.IsNullOrEmpty(savePath))
                {
                    try { checkDir = Path.GetDirectoryName(savePath); } catch { }
                }
                Dictionary<string, object> local = FindLocalFirmware(model, build, checkDir);
                object lf;
                if (local.TryGetValue("localFile", out lf) && lf != null)
                {
                    Dictionary<string, object> found = new Dictionary<string, object>();
                    found["ok"] = true;
                    found["alreadyExists"] = true;
                    found["localFile"] = lf;
                    found["samfwUrl"] = samfwUrl;
                    return found;
                }

                if (fallbackOnly)
                {
                    Dictionary<string, object> fb = new Dictionary<string, object>();
                    fb["ok"] = true;
                    fb["mode"] = "browser_watch";
                    fb["samfwUrl"] = samfwUrl;
                    fb["firmwareDir"] = _fwDir;
                    fb["downloadsDir"] = _downloadsDir;
                    return fb;
                }

                return StartDirectFusDownload(normModel, cscUp, build, savePath, checkDir, samfwUrl);
            }
            if (path == "/api/samsung/download-status")
            {
                return GetDownloadStatus();
            }
            if (path == "/api/samsung/download-abort" && method == "POST")
            {
                return AbortDirectDownload();
            }
            if (path == "/api/samsung/flash" && method == "POST")
            {
                return StartSamsungFlash(body);
            }
            if (path == "/api/samsung/flash-status")
            {
                return GetFlashStatus();
            }
            if (path == "/api/samsung/abort" && method == "POST")
            {
                return AbortFlash();
            }
            if (path == "/api/samsung/flash-clear" && method == "POST")
            {
                return ClearFlashState();
            }
            if (path == "/api/device/bootloader")
            {
                return CheckBootloader();
            }
            if (path == "/api/device/action" && method == "POST")
            {
                return RunDeviceAction(GetStr(body, "action"));
            }
            if (path == "/api/xiaomi/detect")
            {
                return DetectXiaomi();
            }
            if (path == "/api/xiaomi/fw-check")
            {
                string xc; query.TryGetValue("codename", out xc);
                string xr; query.TryGetValue("region", out xr);
                string xct; query.TryGetValue("connType", out xct);
                string xu; query.TryGetValue("unlocked", out xu);
                string xref; query.TryGetValue("refresh", out xref);
                bool miForce = string.Equals(xref, "1", StringComparison.OrdinalIgnoreCase) || string.Equals(xref, "true", StringComparison.OrdinalIgnoreCase);
                return CheckXiaomiFw(xc, xr, xct, xu, miForce);
            }
            if (path == "/api/xiaomi/local-fw")
            {
                string xc; query.TryGetValue("codename", out xc);
                string xv; query.TryGetValue("version", out xv);
                string xm; query.TryGetValue("method", out xm);
                string xd; query.TryGetValue("saveDir", out xd);
                string xp; query.TryGetValue("path", out xp);
                return FindXiaomiLocalFirmware(xc, xv, xm, xd, xp);
            }
            if (path == "/api/xiaomi/pick-file" && method == "POST")
            {
                return PickXiaomiFirmwareFile();
            }
            if (path == "/api/xiaomi/pick-save-path" && method == "POST")
            {
                return PickSaveLocation(GetStr(body, "suggestedName"));
            }
            if (path == "/api/xiaomi/download" && method == "POST")
            {
                return StartXiaomiDownload(body);
            }
            if (path == "/api/xiaomi/download-status")
            {
                return GetMiDownloadStatus();
            }
            if (path == "/api/xiaomi/download-abort" && method == "POST")
            {
                return AbortMiDownload();
            }
            if (path == "/api/xiaomi/flash" && method == "POST")
            {
                return StartXiaomiFlash(body);
            }
            if (path == "/api/xiaomi/flash-status")
            {
                return GetMiFlashStatus();
            }
            if (path == "/api/xiaomi/abort" && method == "POST")
            {
                return AbortMiFlash();
            }
            if (path == "/api/xiaomi/flash-clear" && method == "POST")
            {
                return ClearMiFlashState();
            }
            if (path == "/api/xiaomi/action" && method == "POST")
            {
                bool cnf = body.ContainsKey("confirm") && (body["confirm"] is bool) && (bool)body["confirm"];
                return RunXiaomiAction(GetStr(body, "action"), cnf);
            }
            if (path == "/api/auto-detect")
            {
                return AutoDetectConnectedBrand();
            }
            if (path == "/api/oem/detect")
            {
                string brand = query.ContainsKey("brand") ? query["brand"] : "oppo";
                return DetectOemDevice(brand);
            }
            if (path == "/api/oem/fw-check")
            {
                string brand = query.ContainsKey("brand") ? query["brand"] : "oppo";
                string model = query.ContainsKey("model") ? query["model"] : "";
                string region = query.ContainsKey("region") ? query["region"] : "";
                string exactPath = query.ContainsKey("exactPath") ? query["exactPath"] : "";
                string otaVersion = query.ContainsKey("otaVersion") ? query["otaVersion"] : "";
                string marketName = query.ContainsKey("marketName") ? query["marketName"] : "";
                string refresh = query.ContainsKey("refresh") ? query["refresh"] : "";
                bool oemForce = string.Equals(refresh, "1", StringComparison.OrdinalIgnoreCase) || string.Equals(refresh, "true", StringComparison.OrdinalIgnoreCase);
                return CheckOemFw(brand, model, region, exactPath, otaVersion, marketName, oemForce);
            }
            if (path == "/api/oem/local-fw")
            {
                string brand = query.ContainsKey("brand") ? query["brand"] : "oppo";
                string model = query.ContainsKey("model") ? query["model"] : "";
                string ver = query.ContainsKey("version") ? query["version"] : "";
                string exactPath = query.ContainsKey("exactPath") ? query["exactPath"] : "";
                return CheckOemLocalFw(brand, model, ver, exactPath);
            }
            if (path == "/api/oem/pick-file" && method == "POST")
            {
                return PickOemFirmwareFile(GetStr(body, "brand"));
            }
            if (path == "/api/oem/pick-save-path" && method == "POST")
            {
                return PickSaveLocation(GetStr(body, "suggestedName"));
            }
            if (path == "/api/oem/download" && method == "POST")
            {
                return StartOemDownload(body);
            }
            if (path == "/api/oem/download-status")
            {
                return GetOemDownloadStatus();
            }
            if (path == "/api/oem/download-abort" && method == "POST")
            {
                return AbortOemDownload();
            }
            if (path == "/api/oem/flash" && method == "POST")
            {
                return StartOemFlash(body);
            }
            if (path == "/api/oem/flash-status")
            {
                return GetOemFlashStatus();
            }
            if (path == "/api/oem/abort" && method == "POST")
            {
                return AbortOemFlash();
            }
            if (path == "/api/oem/flash-clear" && method == "POST")
            {
                return ClearOemFlashState();
            }
            if (path == "/api/oem/action" && method == "POST")
            {
                return RunOemAction(GetStr(body, "brand"), GetStr(body, "action"));
            }
            if (path == "/api/backup/config" && method == "GET")
            {
                return GetBackupConfig();
            }
            if (path == "/api/backup/config" && method == "POST")
            {
                return SaveBackupConfig(body);
            }
            if (path == "/api/backup/pick-root" && method == "POST")
            {
                return PickBackupRootFolder();
            }
            if (path == "/api/backup/setup-ios-tools" && method == "POST")
            {
                return StartSetupIosTools();
            }
            if (path == "/api/backup/install-apple-driver" && method == "POST")
            {
                return StartInstallAppleDriver();
            }
            if (path == "/api/backup/detect")
            {
                return DetectBackupDevices();
            }
            if (path == "/api/backup/ios-pair" && method == "POST")
            {
                return PairIosDevice(GetStr(body, "udid"));
            }
            if (path == "/api/backup/scan-android")
            {
                string ser;
                query.TryGetValue("serial", out ser);
                return ScanAndroidBackupCategories(ser ?? "");
            }
            if (path == "/api/backup/start" && method == "POST")
            {
                return StartBackupJob(body);
            }
            if (path == "/api/backup/restore" && method == "POST")
            {
                return StartRestoreJob(body);
            }
            if (path == "/api/backup/status")
            {
                return GetBackupStatus();
            }
            if (path == "/api/backup/abort" && method == "POST")
            {
                return AbortBackupJob();
            }
            if (path == "/api/backup/clear" && method == "POST")
            {
                return ClearBackupState();
            }
            if (path == "/api/backup/list")
            {
                return ListBackups();
            }
            if (path == "/api/backup/update-meta" && method == "POST")
            {
                return UpdateBackupMeta(body);
            }
            if (path == "/api/backup/open-folder" && method == "POST")
            {
                return OpenBackupFolder(GetStr(body, "backupId"));
            }
            if (path == "/api/backup/delete" && method == "POST")
            {
                return DeleteBackupFolder(GetStr(body, "backupId"));
            }
            if (path == "/api/tools/setup-adb" && method == "POST")
            {
                return StartSetupAdb();
            }
            if (path == "/api/tools/install-usb-driver" && method == "POST")
            {
                return StartInstallUsbDriver(GetStr(body, "brand"));
            }
            if (path == "/api/tools/open-folder" && method == "POST")
            {
                string targetDir = Directory.Exists(_sharedToolsDir) ? _sharedToolsDir : _toolsDir;
                try { Process.Start("explorer.exe", "\"" + targetDir + "\""); } catch { }
                Dictionary<string, object> of = new Dictionary<string, object>();
                of["ok"] = true;
                of["path"] = targetDir;
                return of;
            }
            if (path == "/api/self-update" && method == "POST")
            {
                bool force = body != null && body.ContainsKey("force") && Convert.ToBoolean(body["force"]);
                return StartSelfUpdate(force, false);
            }
            if (path == "/api/shutdown" && method == "POST")
            {
                Task.Run(delegate {
                    Thread.Sleep(180);
                    Stop();
                    try { Application.Exit(); } catch { }
                });
                Dictionary<string, object> sd = new Dictionary<string, object>();
                sd["ok"] = true;
                sd["stopping"] = true;
                return sd;
            }
            Dictionary<string, object> nf = new Dictionary<string, object>();
            nf["ok"] = false;
            nf["error"] = "Endpoint not found: " + path;
            return nf;
        }

        private string[] GetDriverStoreDirNames()
        {
            try
            {
                string repoDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), @"System32\DriverStore\FileRepository");
                if (!Directory.Exists(repoDir)) return new string[0];
                string[] dirs = Directory.GetDirectories(repoDir);
                string[] names = new string[dirs.Length];
                for (int i = 0; i < dirs.Length; i++) names[i] = Path.GetFileName(dirs[i]).ToLowerInvariant();
                return names;
            }
            catch { }
            return new string[0];
        }

        private static bool HasDriverStoreMatchInList(string[] dirNames, string[] prefixes)
        {
            if (dirNames == null || prefixes == null) return false;
            for (int i = 0; i < dirNames.Length; i++)
            {
                string dn = dirNames[i];
                for (int j = 0; j < prefixes.Length; j++)
                {
                    if (dn.StartsWith(prefixes[j], StringComparison.OrdinalIgnoreCase)) return true;
                }
            }
            return false;
        }

        private void InvalidateDriverCache()
        {
            lock (_infVidLock) { _infVidCacheTime = DateTime.MinValue; }
            lock (_drvCacheLock) { _drvCacheTime = DateTime.MinValue; _drvCache = null; }
        }

        private string GetCombinedOemInfText()
        {
            lock (_infVidLock)
            {
                if ((DateTime.UtcNow - _infVidCacheTime).TotalSeconds < 30.0) return _infVidText;
                StringBuilder sb = new StringBuilder();
                try
                {
                    string infDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "INF");
                    if (Directory.Exists(infDir))
                    {
                        string[] files = Directory.GetFiles(infDir, "oem*.inf");
                        for (int i = 0; i < files.Length; i++)
                        {
                            try
                            {
                                FileInfo fi = new FileInfo(files[i]);
                                if (fi.Length > 1048576) continue;
                                sb.AppendLine(File.ReadAllText(files[i], Encoding.UTF8));
                            }
                            catch { }
                        }
                    }
                }
                catch { }
                _infVidText = sb.ToString();
                _infVidCacheTime = DateTime.UtcNow;
                return _infVidText;
            }
        }

        private bool HasOemInfMatch(string[] tokens)
        {
            string txt = GetCombinedOemInfText();
            if (string.IsNullOrEmpty(txt) || tokens == null) return false;
            for (int i = 0; i < tokens.Length; i++)
            {
                if (!string.IsNullOrEmpty(tokens[i]) && txt.IndexOf(tokens[i], StringComparison.OrdinalIgnoreCase) >= 0) return true;
            }
            return false;
        }

        private Dictionary<string, object> DetectDrivers()
        {
            return DetectDrivers(false);
        }

        private Dictionary<string, object> DetectDrivers(bool forceRefresh)
        {
            if (!forceRefresh)
            {
                lock (_drvCacheLock)
                {
                    if (_drvCache != null && (DateTime.UtcNow - _drvCacheTime).TotalSeconds < 12.0)
                    {
                        return new Dictionary<string, object>(_drvCache);
                    }
                }
            }
            else
            {
                InvalidateDriverCache();
            }

            bool samsungUsb = false;
            string samsungDetail = "";
            bool regXiaomi = false;
            bool regOppo = false;
            bool regRealme = false;
            bool regVivo = false;
            bool regHonor = false;
            bool regGoogleAndroid = false;
            bool regApple = false;

            try
            {
                string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
                string pf86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
                string[] samDirs = new[] {
                    string.IsNullOrEmpty(pf) ? "" : Path.Combine(pf, @"SAMSUNG\USB Drivers"),
                    string.IsNullOrEmpty(pf86) ? "" : Path.Combine(pf86, @"SAMSUNG\USB Drivers")
                };
                for (int i = 0; i < samDirs.Length; i++)
                {
                    if (!string.IsNullOrEmpty(samDirs[i]) && Directory.Exists(samDirs[i]))
                    {
                        samsungUsb = true;
                        samsungDetail = "Program Files";
                        break;
                    }
                }
                string[] vivoDirs = new[] {
                    string.IsNullOrEmpty(pf) ? "" : Path.Combine(pf, "vivo_usb_driver_lite_en"),
                    string.IsNullOrEmpty(pf86) ? "" : Path.Combine(pf86, "vivo_usb_driver_lite_en"),
                    string.IsNullOrEmpty(pf) ? "" : Path.Combine(pf, "vivo_usb_driver"),
                    string.IsNullOrEmpty(pf86) ? "" : Path.Combine(pf86, "vivo_usb_driver"),
                    string.IsNullOrEmpty(pf) ? "" : Path.Combine(pf, @"vivo\USB Driver"),
                    string.IsNullOrEmpty(pf86) ? "" : Path.Combine(pf86, @"vivo\USB Driver")
                };
                for (int i = 0; i < vivoDirs.Length; i++)
                {
                    if (!string.IsNullOrEmpty(vivoDirs[i]) && Directory.Exists(vivoDirs[i]))
                    {
                        regVivo = true;
                        break;
                    }
                }
            }
            catch { }

            string[] regPaths = new[] {
                @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
                @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
            };
            for (int rp = 0; rp < regPaths.Length; rp++)
            {
                try
                {
                    using (RegistryKey baseKey = Registry.LocalMachine.OpenSubKey(regPaths[rp]))
                    {
                        if (baseKey == null) continue;
                        string[] subs = baseKey.GetSubKeyNames();
                        for (int i = 0; i < subs.Length; i++)
                        {
                            try
                            {
                                using (RegistryKey sk = baseKey.OpenSubKey(subs[i]))
                                {
                                    if (sk == null) continue;
                                    string dn = Convert.ToString(sk.GetValue("DisplayName") ?? "");
                                    if (string.IsNullOrEmpty(dn)) continue;
                                    if (!samsungUsb && dn.IndexOf("samsung", StringComparison.OrdinalIgnoreCase) >= 0 && dn.IndexOf("usb", StringComparison.OrdinalIgnoreCase) >= 0)
                                    {
                                        string ver = Convert.ToString(sk.GetValue("DisplayVersion") ?? "").Trim();
                                        samsungUsb = true;
                                        samsungDetail = string.IsNullOrEmpty(ver) ? dn : ("v" + ver);
                                    }
                                    if (dn.IndexOf("xiaomi", StringComparison.OrdinalIgnoreCase) >= 0 || dn.IndexOf("miflash", StringComparison.OrdinalIgnoreCase) >= 0) regXiaomi = true;
                                    if (dn.IndexOf("oppo", StringComparison.OrdinalIgnoreCase) >= 0 || dn.IndexOf("oplus", StringComparison.OrdinalIgnoreCase) >= 0) regOppo = true;
                                    if (dn.IndexOf("realme", StringComparison.OrdinalIgnoreCase) >= 0) regRealme = true;
                                    if (dn.IndexOf("vivo", StringComparison.OrdinalIgnoreCase) >= 0) regVivo = true;
                                    if (dn.IndexOf("honor", StringComparison.OrdinalIgnoreCase) >= 0 || dn.IndexOf("huawei", StringComparison.OrdinalIgnoreCase) >= 0 || dn.IndexOf("hisuite", StringComparison.OrdinalIgnoreCase) >= 0) regHonor = true;
                                    if (dn.IndexOf("android usb", StringComparison.OrdinalIgnoreCase) >= 0 || dn.IndexOf("google usb", StringComparison.OrdinalIgnoreCase) >= 0) regGoogleAndroid = true;
                                    if (dn.IndexOf("apple mobile device", StringComparison.OrdinalIgnoreCase) >= 0 || dn.IndexOf("itunes", StringComparison.OrdinalIgnoreCase) >= 0 || dn.IndexOf("apple devices", StringComparison.OrdinalIgnoreCase) >= 0) regApple = true;
                                }
                            }
                            catch { }
                        }
                    }
                }
                catch { }
            }

            string[] dsDirs = GetDriverStoreDirNames();
            if (!samsungUsb && (HasDriverStoreMatchInList(dsDirs, new[] { "ssudmdm", "ssudbus", "ssudadb" }) || HasOemInfMatch(new[] { "VID_04E8" })))
            {
                samsungUsb = true;
                samsungDetail = "Windows DriverStore (04E8)";
            }

            bool androidUsb = regGoogleAndroid || HasDriverStoreMatchInList(dsDirs, new[] { "android_winusb", "google_usb" }) || HasOemInfMatch(new[] { "VID_18D1" });
            bool qualcomm9008 = HasDriverStoreMatchInList(dsDirs, new[] { "qcusbser", "qcdiag" }) || HasOemInfMatch(new[] { "VID_05C6", "PID_9008" });
            bool mtk = HasDriverStoreMatchInList(dsDirs, new[] { "mtk", "mediatek", "usb2ser" }) || HasOemInfMatch(new[] { "VID_0E8D" });
            bool huaweiCom = HasDriverStoreMatchInList(dsDirs, new[] { "hwusb", "huawei", "honor", "hw_goadb", "hw_cdcacm" }) || HasOemInfMatch(new[] { "VID_12D1", "VID_3517" });

            // Strict per-brand USB verification (no generic androidUsb false-positive)
            bool xiaomiUsb = regXiaomi || HasDriverStoreMatchInList(dsDirs, new[] { "miusb", "xiaomi" }) || HasOemInfMatch(new[] { "VID_2717", "xiaomiwinusb" });
            bool oppoUsb = regOppo || HasDriverStoreMatchInList(dsDirs, new[] { "oppo", "oplus" }) || HasOemInfMatch(new[] { "VID_22D9" });
            bool realmeUsb = regRealme || regOppo || HasDriverStoreMatchInList(dsDirs, new[] { "realme", "oplus", "oppo" }) || HasOemInfMatch(new[] { "VID_22D9" });
            bool vivoUsb = regVivo || HasDriverStoreMatchInList(dsDirs, new[] { "vivo" }) || HasOemInfMatch(new[] { "VID_2D95" });
            bool honorUsb = huaweiCom || regHonor;

            bool appleUsbmuxRunning = false;
            try
            {
                IPEndPoint[] listeners = IPGlobalProperties.GetIPGlobalProperties().GetActiveTcpListeners();
                for (int i = 0; i < listeners.Length; i++)
                {
                    if (listeners[i].Port == 27015) { appleUsbmuxRunning = true; break; }
                }
            }
            catch { }
            if (!appleUsbmuxRunning)
            {
                try
                {
                    string[] apProcs = new[] { "AppleMobileDeviceService", "AppleMobileDeviceProcess" };
                    for (int i = 0; i < apProcs.Length; i++)
                    {
                        Process[] ps = Process.GetProcessesByName(apProcs[i]);
                        bool any = ps != null && ps.Length > 0;
                        if (ps != null) { for (int j = 0; j < ps.Length; j++) { try { ps[j].Dispose(); } catch { } } }
                        if (any) { appleUsbmuxRunning = true; break; }
                    }
                }
                catch { }
            }
            bool appleUsb = appleUsbmuxRunning || regApple || HasDriverStoreMatchInList(dsDirs, new[] { "usbaapl", "netaapl" }) || HasOemInfMatch(new[] { "VID_05AC" });

            Dictionary<string, object> d = new Dictionary<string, object>();
            d["samsungUsb"] = samsungUsb;
            d["samsungDetail"] = samsungDetail;
            d["qualcomm9008"] = qualcomm9008;
            d["mtk"] = mtk;
            d["androidUsb"] = androidUsb;
            d["huaweiCom"] = huaweiCom;
            d["xiaomiUsb"] = xiaomiUsb;
            d["oppoUsb"] = oppoUsb;
            d["realmeUsb"] = realmeUsb;
            d["vivoUsb"] = vivoUsb;
            d["honorUsb"] = honorUsb;
            d["appleUsb"] = appleUsb;
            d["appleUsbmuxRunning"] = appleUsbmuxRunning;
            lock (_drvCacheLock)
            {
                _drvCache = new Dictionary<string, object>(d);
                _drvCacheTime = DateTime.UtcNow;
            }
            return d;
        }

        public static string IdentifyAdbBrand(string adbBrandRaw, string adbMfrRaw, string modelRaw, string extraRaw)
        {
            string b = (adbBrandRaw ?? "").Trim().ToLowerInvariant();
            string m = (adbMfrRaw ?? "").Trim().ToLowerInvariant();
            string mod = (modelRaw ?? "").Trim().ToUpperInvariant();
            string ex = (extraRaw ?? "").Trim().ToLowerInvariant();
            string combined = b + " " + m + " " + ex;

            if (b.Contains("samsung") || m.Contains("samsung") || mod.StartsWith("SM-") || mod.StartsWith("SC-") || mod.StartsWith("GT-")) return "samsung";
            if (b.Contains("realme") || m.Contains("realme") || mod.StartsWith("RMX")) return "realme";
            if (b.Contains("vivo") || b.Contains("iqoo") || m.Contains("vivo") || mod.StartsWith("PD")) return "vivo";
            if (b.Contains("honor") || m.Contains("honor") || b.Contains("huawei") || m.Contains("huawei") || ex.Contains("magicos") || ex.Contains("emui")) return "honor";
            if (b.Contains("oppo") || m.Contains("oppo") || mod.StartsWith("CPH")) return "oppo";
            if (b.Contains("xiaomi") || b.Contains("redmi") || b.Contains("poco") || b.Contains("blackshark") || m.Contains("xiaomi") || ex.Contains("miui") || ex.Contains("hyperos")) return "xiaomi";
            if (combined.Contains("oplus")) return "oppo";
            return "";
        }

        public static bool? ParseBootloaderFromProps(string flashLocked, string vbState, string vbmetaState, string secureLock)
        {
            string fl = (flashLocked ?? "").Trim().ToLowerInvariant();
            string vb = (vbState ?? "").Trim().ToLowerInvariant();
            string vbm = (vbmetaState ?? "").Trim().ToLowerInvariant();
            string sec = (secureLock ?? "").Trim().ToLowerInvariant();
            if (fl == "0") return true;
            if (fl == "1") return false;
            if (vbm == "unlocked") return true;
            if (vbm == "locked") return false;
            if (sec == "unlocked") return true;
            if (sec == "locked") return false;
            if (vb == "orange") return true;
            if (vb == "green" || vb == "yellow") return false;
            return null;
        }

        public static string IdentifyBrandFromUsbVid(string pnpIdsCombined, string productHint)
        {
            string pnp = (pnpIdsCombined ?? "").Trim().ToUpperInvariant();
            string prod = (productHint ?? "").Trim().ToUpperInvariant();
            if (prod.StartsWith("SM-") || prod.StartsWith("SC-") || prod.StartsWith("GT-")) return "samsung";
            if (prod.StartsWith("RMX")) return "realme";
            if (prod.StartsWith("CPH")) return "oppo";
            if (prod.StartsWith("PD")) return "vivo";
            if (pnp.Contains("VID_04E8")) return "samsung";
            if (pnp.Contains("VID_2717")) return "xiaomi";
            if (pnp.Contains("VID_2D95")) return "vivo";
            if (pnp.Contains("VID_12D1") || pnp.Contains("VID_3517")) return "honor";
            if (pnp.Contains("VID_22D9")) return prod.StartsWith("RMX") ? "realme" : "oppo";
            return "";
        }

        private string GetConnectedUsbDeviceIds()
        {
            StringBuilder sb = new StringBuilder();
            try
            {
                using (ManagementObjectSearcher s = new ManagementObjectSearcher(
                    "SELECT DeviceID, Name FROM Win32_PnPEntity WHERE Status='OK' AND (DeviceID LIKE '%VID_04E8%' OR DeviceID LIKE '%VID_2717%' OR DeviceID LIKE '%VID_22D9%' OR DeviceID LIKE '%VID_2D95%' OR DeviceID LIKE '%VID_12D1%' OR DeviceID LIKE '%VID_3517%')"))
                {
                    foreach (ManagementObject mo in s.Get())
                    {
                        sb.AppendLine(Convert.ToString(mo["DeviceID"] ?? "") + " " + Convert.ToString(mo["Name"] ?? ""));
                    }
                }
            }
            catch { }
            return sb.ToString();
        }

        private Dictionary<string, object> AutoDetectConnectedBrand()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["connected"] = false;
            res["brand"] = "";
            res["connType"] = "";
            res["serial"] = "";
            res["model"] = "";
            res["commercialName"] = "";
            res["port"] = "";
            res["mode"] = "";
            res["bootloaderUnlocked"] = null;
            res["strategyHint"] = "";

            string dlCom = "";
            string mdmCom = "";
            FindSamsungComPorts(out dlCom, out mdmCom);
            if (!string.IsNullOrEmpty(dlCom))
            {
                res["connected"] = true;
                res["brand"] = "samsung";
                res["connType"] = "download";
                res["port"] = dlCom;
                res["mode"] = "Download Mode (Odin)";
                res["strategyHint"] = "Samsung Odin \u2014 n\u1ea1p ROM g\u1ed1c tr\u1ef1c ti\u1ebfp, kh\u00f4ng c\u1ea7n Unlock Bootloader";
                return res;
            }

            string pnpIds = GetConnectedUsbDeviceIds();
            ToolPaths tp = LocateTools();

            if (!string.IsNullOrEmpty(tp.adbPath))
            {
                string devList = RunCmd(tp.adbPath, "devices -l", 2500);
                string sideloadSerial = "";
                string adbSerial = "";
                string[] dlLines = (devList ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mSide = Regex.Match(ln, @"^(\S+)\s+sideload\b", RegexOptions.IgnoreCase);
                    if (mSide.Success && string.IsNullOrEmpty(sideloadSerial)) { sideloadSerial = mSide.Groups[1].Value.Trim(); continue; }
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b", RegexOptions.IgnoreCase);
                    if (mDev.Success && string.IsNullOrEmpty(adbSerial)) { adbSerial = mDev.Groups[1].Value.Trim(); }
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    string propsRaw = RunCmd(
                        tp.adbPath,
                        "-s " + adbSerial + " shell \"getprop ro.product.brand; echo '@@'; getprop ro.product.manufacturer; echo '@@'; getprop ro.product.model; echo '@@'; getprop ro.product.device; echo '@@'; getprop ro.product.marketname; echo '@@'; getprop ro.oppo.market.name; echo '@@'; getprop ro.vivo.market.name; echo '@@'; getprop ro.config.marketing_name; echo '@@'; getprop ro.miui.ui.version.name; echo '@@'; getprop ro.build.display.id; echo '@@'; getprop ro.boot.flash.locked; echo '@@'; getprop ro.boot.verifiedbootstate; echo '@@'; getprop ro.boot.vbmeta.device_state; echo '@@'; getprop ro.secureboot.lockstate\"",
                        3000
                    );
                    string[] segs = (propsRaw ?? "").Split(new[] { "@@" }, StringSplitOptions.None);
                    string pBrand = segs.Length > 0 ? segs[0].Trim() : "";
                    string pMfr = segs.Length > 1 ? segs[1].Trim() : "";
                    string pModel = segs.Length > 2 ? segs[2].Trim() : "";
                    string pDev = segs.Length > 3 ? segs[3].Trim() : "";
                    string pMiMkt = segs.Length > 4 ? segs[4].Trim() : "";
                    string pOppMkt = segs.Length > 5 ? segs[5].Trim() : "";
                    string pVivoMkt = segs.Length > 6 ? segs[6].Trim() : "";
                    string pHwMkt = segs.Length > 7 ? segs[7].Trim() : "";
                    string pMiui = segs.Length > 8 ? segs[8].Trim() : "";
                    string pDisp = segs.Length > 9 ? segs[9].Trim() : "";
                    string pFlashLocked = segs.Length > 10 ? segs[10].Trim() : "";
                    string pVb = segs.Length > 11 ? segs[11].Trim() : "";
                    string pVbmeta = segs.Length > 12 ? segs[12].Trim() : "";
                    string pSecLock = segs.Length > 13 ? segs[13].Trim() : "";

                    string extra = pMiMkt + " " + pOppMkt + " " + pVivoMkt + " " + pHwMkt + " " + pMiui + " " + pDisp;
                    string detected = IdentifyAdbBrand(pBrand, pMfr, pModel, extra);
                    if (string.IsNullOrEmpty(detected)) detected = IdentifyBrandFromUsbVid(pnpIds, pModel);
                    if (!string.IsNullOrEmpty(detected))
                    {
                        bool? bl = ParseBootloaderFromProps(pFlashLocked, pVb, pVbmeta, pSecLock);
                        string cname = pMiMkt;
                        if (string.IsNullOrEmpty(cname)) cname = pOppMkt;
                        if (string.IsNullOrEmpty(cname)) cname = pVivoMkt;
                        if (string.IsNullOrEmpty(cname)) cname = pHwMkt;
                        if (string.IsNullOrEmpty(cname)) cname = pModel;
                        if (string.IsNullOrEmpty(cname)) cname = pDev;

                        string hint = "\u0110\u00e3 nh\u1eadn di\u1ec7n qua ADB \u2014 t\u1ef1 ch\u1ecdn ch\u1ebf \u0111\u1ed9 n\u1ea1p ph\u00f9 h\u1ee3p";
                        if (detected == "samsung") hint = "Samsung \u2014 n\u1ea1p ROM g\u1ed1c qua Odin (kh\u00f4ng c\u1ea7n Unlock BL)";
                        else if (bl.HasValue && bl.Value) hint = "Bootloader \u0110\u00c3 M\u1ede \u2014 m\u1edf n\u1ea1p Fastboot & Recovery";
                        else if (bl.HasValue && !bl.Value) hint = "Bootloader \u0110ANG KH\u00d3A \u2014 t\u1ef1 ch\u1ecdn Recovery / OTA \u0111\u00fang v\u00f9ng g\u1ed1c";

                        res["connected"] = true;
                        res["brand"] = detected;
                        res["connType"] = "adb";
                        res["serial"] = adbSerial;
                        res["model"] = string.IsNullOrEmpty(pModel) ? pDev : pModel;
                        res["commercialName"] = cname;
                        res["port"] = "ADB (" + adbSerial + ")";
                        res["mode"] = "Android ADB";
                        res["bootloaderUnlocked"] = bl;
                        res["strategyHint"] = hint;
                        return res;
                    }
                }

                if (!string.IsNullOrEmpty(sideloadSerial))
                {
                    string detected = IdentifyBrandFromUsbVid(pnpIds, "");
                    if (string.IsNullOrEmpty(detected))
                    {
                        try
                        {
                            Dictionary<string, string> miInfo = MiAssistantAdbClient.ReadDeviceInfo(sideloadSerial);
                            if (miInfo != null && miInfo.ContainsKey("device") && !string.IsNullOrEmpty(miInfo["device"]))
                            {
                                detected = "xiaomi";
                                string unusedRgn;
                                string baseCode = XiaomiFirmwareCatalog.StripRegionSuffix(miInfo["device"], out unusedRgn);
                                res["model"] = baseCode;
                                string cName = _miCatalog != null ? _miCatalog.LookupCommercialName(baseCode) : "";
                                res["commercialName"] = string.IsNullOrEmpty(cName) ? ("Xiaomi " + baseCode) : cName;
                            }
                        }
                        catch { }
                    }
                    if (!string.IsNullOrEmpty(detected))
                    {
                        res["connected"] = true;
                        res["brand"] = detected;
                        res["connType"] = "sideload";
                        res["serial"] = sideloadSerial;
                        res["port"] = "Recovery Sideload (" + sideloadSerial + ")";
                        res["mode"] = detected == "xiaomi" ? "Mi Assistant (Sideload)" : "Recovery Sideload";
                        res["strategyHint"] = "Recovery Sideload \u2014 n\u1ea1p ROM g\u1ed1c \u0111\u00fang v\u00f9ng kh\u00f4ng c\u1ea7n Unlock BL";
                        return res;
                    }
                }
            }

            if (!string.IsNullOrEmpty(tp.fastbootPath))
            {
                string fbDev = RunCmdCombined(tp.fastbootPath, "devices", 2000);
                Match fm = Regex.Match(fbDev ?? "", @"^(\S+)\s+fastboot\b", RegexOptions.IgnoreCase | RegexOptions.Multiline);
                if (fm.Success)
                {
                    string fbSerial = fm.Groups[1].Value.Trim();
                    string infoTxt = RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar product", 2000) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar unlocked", 2000) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem device-info", 2000);
                    Match mp = Regex.Match(infoTxt, @"product:\s*(\S+)", RegexOptions.IgnoreCase);
                    string prod = mp.Success ? mp.Groups[1].Value.Trim() : "";
                    if (string.IsNullOrEmpty(prod) || pnpIds.ToUpperInvariant().Contains("VID_12D1") || pnpIds.ToUpperInvariant().Contains("VID_3517"))
                    {
                        string hModelOut = RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem get-product-model", 1800);
                        Match hm = Regex.Match(hModelOut ?? "", @"(?:model:|get-product-model:)\s*([^\r\n]+)", RegexOptions.IgnoreCase);
                        if (hm.Success)
                        {
                            string hmVal = hm.Groups[1].Value.Replace("(bootloader)", "").Trim();
                            if (!string.IsNullOrEmpty(hmVal)) prod = hmVal;
                        }
                    }

                    bool? bl = null;
                    Match mu = Regex.Match(infoTxt, @"unlocked:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (mu.Success)
                    {
                        string uv = mu.Groups[1].Value.Trim().ToLowerInvariant();
                        if (uv == "yes" || uv == "true" || uv == "1") bl = true;
                        else if (uv == "no" || uv == "false" || uv == "0") bl = false;
                    }
                    else if (Regex.IsMatch(infoTxt, @"Device unlocked:\s*true|FB LockState:\s*UNLOCKED|USER LockState:\s*UNLOCKED", RegexOptions.IgnoreCase))
                    {
                        bl = true;
                    }
                    else if (Regex.IsMatch(infoTxt, @"Device unlocked:\s*false|FB LockState:\s*LOCKED|USER LockState:\s*LOCKED", RegexOptions.IgnoreCase))
                    {
                        bl = false;
                    }

                    string detected = IdentifyBrandFromUsbVid(pnpIds, prod);
                    if (string.IsNullOrEmpty(detected) && _miCatalog != null && !string.IsNullOrEmpty(prod) && !string.IsNullOrEmpty(_miCatalog.LookupCommercialName(prod)))
                    {
                        detected = "xiaomi";
                    }
                    if (!string.IsNullOrEmpty(detected))
                    {
                        string hint = "Fastboot USB \u2014 t\u1ef1 ch\u1ecdn c\u00e1ch n\u1ea1p theo tr\u1ea1ng th\u00e1i Bootloader";
                        if (bl.HasValue && bl.Value) hint = "Fastboot (BL \u0110\u00c3 M\u1ede) \u2014 s\u1eb5n s\u00e0ng n\u1ea1p Fastboot";
                        else if (bl.HasValue && !bl.Value) hint = "Fastboot (BL \u0110ANG KH\u00d3A) \u2014 c\u1ea7n chuy\u1ec3n Recovery / OTA \u0111\u00fang v\u00f9ng g\u1ed1c";

                        res["connected"] = true;
                        res["brand"] = detected;
                        res["connType"] = "fastboot";
                        res["serial"] = fbSerial;
                        res["model"] = prod;
                        res["commercialName"] = prod;
                        res["port"] = "Fastboot (" + fbSerial + ")";
                        res["mode"] = "Fastboot USB";
                        res["bootloaderUnlocked"] = bl;
                        res["strategyHint"] = hint;
                        return res;
                    }
                }
            }

            string pnpUpper = pnpIds.ToUpperInvariant();
            if (pnpUpper.Contains("VID_04E8"))
            {
                res["connected"] = true;
                res["brand"] = "samsung";
                res["connType"] = "usb";
                res["port"] = string.IsNullOrEmpty(mdmCom) ? "Samsung USB" : mdmCom;
                res["mode"] = "Samsung USB";
                res["strategyHint"] = "Samsung \u2014 n\u1ea1p ROM g\u1ed1c qua Odin (kh\u00f4ng c\u1ea7n Unlock BL)";
                return res;
            }
            if (pnpUpper.Contains("VID_12D1") && pnpUpper.Contains("PID_3609"))
            {
                res["connected"] = true;
                res["brand"] = "honor";
                res["connType"] = "huawei_com1";
                res["port"] = "USB COM 1.0";
                res["mode"] = "Testpoint COM 1.0";
                res["strategyHint"] = "Honor USB COM 1.0 \u2014 c\u1ea7n file board/Auth";
                return res;
            }

            try
            {
                using (ManagementObjectSearcher edlSearch = new ManagementObjectSearcher(
                    "SELECT Name, DeviceID FROM Win32_PnPEntity WHERE Status='OK' AND (Name LIKE '%9008%' OR DeviceID LIKE '%PID_9008%' OR Name LIKE '%MediaTek%' OR DeviceID LIKE '%VID_0E8D%')"))
                {
                    foreach (ManagementObject mo in edlSearch.Get())
                    {
                        string name = Convert.ToString(mo["Name"] ?? "");
                        string devId = Convert.ToString(mo["DeviceID"] ?? "").ToUpperInvariant();
                        Match cm = Regex.Match(name, @"\(COM(\d+)\)");
                        string com = cm.Success ? ("COM" + cm.Groups[1].Value) : "USB";
                        if (devId.Contains("PID_9008") || name.IndexOf("9008", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            res["connected"] = true;
                            res["brand"] = "edl_ambiguous";
                            res["connType"] = "edl9008";
                            res["port"] = com;
                            res["mode"] = "Qualcomm 9008";
                            res["strategyHint"] = "C\u1ed5ng c\u1ee9u boot s\u00e2u \u2014 b\u1ea5m ch\u1ecdn h\u00e3ng m\u00e1y b\u00ean d\u01b0\u1edbi";
                            return res;
                        }
                        if (devId.Contains("VID_0E8D") && (devId.Contains("PID_0003") || devId.Contains("PID_2000") || name.IndexOf("PreLoader", StringComparison.OrdinalIgnoreCase) >= 0 || name.IndexOf("USB Port", StringComparison.OrdinalIgnoreCase) >= 0))
                        {
                            res["connected"] = true;
                            res["brand"] = "edl_ambiguous";
                            res["connType"] = "mtk_brom";
                            res["port"] = com;
                            res["mode"] = "MediaTek BROM";
                            res["strategyHint"] = "C\u1ed5ng c\u1ee9u boot s\u00e2u \u2014 b\u1ea5m ch\u1ecdn h\u00e3ng m\u00e1y b\u00ean d\u01b0\u1edbi";
                            return res;
                        }
                    }
                }
            }
            catch { }

            return res;
        }

        private Dictionary<string, object> BuildHealth(bool forceDriverRefresh)
        {
            ToolPaths tp = LocateTools();
            Dictionary<string, object> tools = new Dictionary<string, object>();
            tools["adb"] = !string.IsNullOrEmpty(tp.adbPath);
            tools["fastboot"] = !string.IsNullOrEmpty(tp.fastbootPath);
            tools["odin"] = true;
            tools["odinBuiltin"] = true;
            tools["odinEngine"] = "Odin/Loke v3/v4 (Native C#)";
            tools["xiaomiBuiltin"] = true;
            tools["xiaomiEngine"] = "Fastboot + Mi Assistant (Native C#)";
            tools["oemBuiltin"] = true;
            tools["oemEngine"] = "Multi-OEM Auto-Pilot (OPPO/Vivo/Realme/Honor)";
            tools["driverInstallBuiltin"] = true;
            tools["driverAutoInstall"] = true;
            tools["autoDetectBuiltin"] = true;
            tools["driverSetupStatus"] = _drvSetupStatus;
            tools["driverSetupBrand"] = _drvSetupBrand;
            tools["driverSetupMsg"] = _drvSetupMsg;
            tools["selfUpdateBuiltin"] = true;
            tools["selfUpdateStatus"] = _selfUpdStatus;
            tools["selfUpdateMsg"] = _selfUpdMsg;
            tools["selfUpdateTarget"] = _selfUpdTarget;
            tools["adbPath"] = tp.adbPath;
            tools["sharedToolsDir"] = _sharedToolsDir;
            tools["fusDirect"] = true;
            tools["odinPath"] = "Tich hop san (Odin/Loke Native)";
            tools["setupStatus"] = _setupStatus;
            tools["backupBuiltin"] = true;
            tools["ios"] = !string.IsNullOrEmpty(tp.iosBackupPath) && !string.IsNullOrEmpty(tp.iosIdPath);
            tools["iosSetupStatus"] = _iosSetupStatus;
            tools["iosSetupMsg"] = _iosSetupMsg;
            tools["backupRunning"] = IsBackupBusy();

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["name"] = "T&T Mobile Bridge PC";
            res["version"] = BRIDGE_VERSION;
            res["port"] = _port;
            res["platform"] = "windows";
            res["firmwareDir"] = _fwDir;
            res["downloadsDir"] = _downloadsDir;
            res["tools"] = tools;
            res["drivers"] = DetectDrivers(forceDriverRefresh);
            return res;
        }

        private string NormalizeModel(string raw)
        {
            string s = (raw ?? "").Trim().ToUpperInvariant().Replace(" ", "");
            if (string.IsNullOrEmpty(s)) return "";
            return s.StartsWith("SM-") ? s : ("SM-" + s);
        }

        private string ExtractBitFromAp(string ap)
        {
            if (string.IsNullOrEmpty(ap)) return "";
            string clean = ap.Trim();
            if (clean.Length >= 5)
            {
                char ch = clean[clean.Length - 5];
                if (char.IsLetterOrDigit(ch))
                {
                    return "Bit " + char.ToUpperInvariant(ch);
                }
            }
            return "";
        }

        private string RunCmd(string exePath, string args, int timeoutMs)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = exePath;
                psi.Arguments = args;
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                psi.StandardErrorEncoding = Encoding.UTF8;
                using (Process p = Process.Start(psi))
                {
                    Task<string> outTask = p.StandardOutput.ReadToEndAsync();
                    Task<string> errTask = p.StandardError.ReadToEndAsync();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                    }
                    try { errTask.Wait(200); } catch { }
                    string outTxt = "";
                    try { if (outTask.Wait(350)) outTxt = outTask.Result; } catch { }
                    return outTxt ?? "";
                }
            }
            catch
            {
                return "";
            }
        }

        private string RunCmdCombined(string exePath, string args, int timeoutMs)
        {
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = exePath;
                psi.Arguments = args;
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                psi.StandardErrorEncoding = Encoding.UTF8;
                using (Process p = Process.Start(psi))
                {
                    Task<string> outTask = p.StandardOutput.ReadToEndAsync();
                    Task<string> errTask = p.StandardError.ReadToEndAsync();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                    }
                    string outTxt = "";
                    string errTxt = "";
                    try { if (outTask.Wait(350)) outTxt = outTask.Result; } catch { }
                    try { if (errTask.Wait(350)) errTxt = errTask.Result; } catch { }
                    return ((outTxt ?? "") + "\n" + (errTxt ?? "")).Trim();
                }
            }
            catch
            {
                return "";
            }
        }

        private Dictionary<string, object> CheckBootloader()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["connected"] = false;
            res["channel"] = "none";
            res["status"] = "none";
            res["label"] = "Ch\u01b0a k\u1ebft n\u1ed1i thi\u1ebft b\u1ecb";
            res["hint"] = "C\u1eafm c\u00e1p USB (b\u1eadt G\u1ee1 l\u1ed7i USB ADB ho\u1eb7c \u0111\u01b0a v\u00e0o Fastboot) r\u1ed3i b\u1ea5m Ki\u1ec3m tra l\u1ea1i.";

            ToolPaths tp = LocateTools();

            // 1. Check via ADB
            if (!string.IsNullOrEmpty(tp.adbPath))
            {
                string devList = RunCmd(tp.adbPath, "devices", 2500);
                string adbSerial = "";
                string[] dlLines = devList.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b");
                    if (mDev.Success) { adbSerial = mDev.Groups[1].Value; break; }
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    string propsRaw = RunCmd(tp.adbPath, "-s " + adbSerial + " shell \"getprop ro.boot.flash.locked; echo '@@'; getprop ro.boot.verifiedbootstate; echo '@@'; getprop sys.oem_unlock_allowed; echo '@@'; getprop ro.oem_unlock_supported; echo '@@'; getprop ro.boot.warranty_bit; echo '@@'; getprop ro.boot.kg.status; echo '@@'; getprop ro.product.model; echo '@@'; getprop ro.product.manufacturer; echo '@@'; getprop ro.boot.vbmeta.device_state; echo '@@'; getprop ro.secureboot.lockstate\"", 3500);
                    string[] segs = propsRaw.Split(new[] { "@@" }, StringSplitOptions.None);
                    string flashLocked = segs.Length > 0 ? segs[0].Trim() : "";
                    string verified = segs.Length > 1 ? segs[1].Trim().ToLowerInvariant() : "";
                    string oemAllowedStr = segs.Length > 2 ? segs[2].Trim() : "";
                    string oemSuppStr = segs.Length > 3 ? segs[3].Trim() : "";
                    string warrantyBit = segs.Length > 4 ? segs[4].Trim() : "";
                    string kgStatus = segs.Length > 5 ? segs[5].Trim() : "";
                    string model = segs.Length > 6 ? segs[6].Trim() : "";
                    string mfg = segs.Length > 7 ? segs[7].Trim() : "";
                    string vbmetaState = segs.Length > 8 ? segs[8].Trim() : "";
                    string secLock = segs.Length > 9 ? segs[9].Trim() : "";

                    bool? blParsed = ParseBootloaderFromProps(flashLocked, verified, vbmetaState, secLock);
                    string st = blParsed.HasValue ? (blParsed.Value ? "unlocked" : "locked") : "unknown";

                    res["connected"] = true;
                    res["channel"] = "adb";
                    res["serial"] = adbSerial;
                    res["status"] = st;
                    res["verifiedBoot"] = string.IsNullOrEmpty(verified) ? "unknown" : verified;
                    if (oemAllowedStr == "1") res["oemUnlockAllowed"] = true;
                    else if (oemAllowedStr == "0") res["oemUnlockAllowed"] = false;
                    else res["oemUnlockAllowed"] = null;
                    res["oemSupported"] = (oemSuppStr == "1");
                    if (!string.IsNullOrEmpty(warrantyBit))
                        res["knoxBit"] = (warrantyBit == "0" || warrantyBit == "1") ? ("0x" + warrantyBit) : warrantyBit;
                    if (!string.IsNullOrEmpty(kgStatus)) res["kgState"] = kgStatus;
                    if (!string.IsNullOrEmpty(model)) res["model"] = model;
                    if (!string.IsNullOrEmpty(mfg)) res["manufacturer"] = mfg;

                    if (st == "unlocked")
                    {
                        res["label"] = "\u0110\u00e3 Unlock Bootloader";
                        res["hint"] = "Thi\u1ebft b\u1ecb \u0111\u00e3 m\u1edf kh\u00f3a Bootloader (c\u00f3 th\u1ec3 n\u1ea1p ROM cook, TWRP, root ho\u1eb7c ROM Stock).";
                    }
                    else if (st == "locked")
                    {
                        res["label"] = "\u0110ang Kh\u00f3a (Locked)";
                        res["hint"] = (res["oemUnlockAllowed"] is bool && (bool)res["oemUnlockAllowed"])
                            ? "Bootloader \u0111ang kh\u00f3a nh\u01b0ng \u0111\u00e3 b\u1eadt OEM Unlock \u2014 n\u1ea1p ROM Stock an to\u00e0n, ho\u1eb7c c\u00f3 th\u1ec3 Unlock trong Download/Fastboot."
                            : "Bootloader \u0111ang kh\u00f3a & ch\u01b0a b\u1eadt OEM Unlock \u2014 ch\u1ec9 n\u00ean n\u1ea1p ROM Stock ch\u00ednh h\u00e3ng (\u0111\u00fang v\u00f9ng & Binary Bit).";
                    }
                    else
                    {
                        res["label"] = "Kh\u00f4ng r\u00f5 tr\u1ea1ng th\u00e1i";
                        res["hint"] = "M\u00e1y \u0111ang k\u1ebft n\u1ed1i ADB nh\u01b0ng ROM kh\u00f4ng tr\u1ea3 thu\u1ed9c t\u00ednh ro.boot.flash.locked. Th\u1eed ki\u1ec3m tra \u1edf Fastboot/Download Mode.";
                    }
                    return res;
                }
            }

            // 2. Check via Fastboot (Xiaomi, OnePlus, Vivo, Nokia...)
            if (!string.IsNullOrEmpty(tp.fastbootPath))
            {
                string fbDev = RunCmdCombined(tp.fastbootPath, "devices", 2500);
                if (!string.IsNullOrWhiteSpace(fbDev) && Regex.IsMatch(fbDev, @"\S+\s+fastboot\b", RegexOptions.IgnoreCase))
                {
                    string fbInfo = RunCmdCombined(tp.fastbootPath, "getvar unlocked", 3000) + "\n" +
                                    RunCmdCombined(tp.fastbootPath, "oem device-info", 3000) + "\n" +
                                    RunCmdCombined(tp.fastbootPath, "oem lock-state info", 2500) + "\n" +
                                    RunCmdCombined(tp.fastbootPath, "oem get-bootinfo", 2500) + "\n" +
                                    RunCmdCombined(tp.fastbootPath, "getvar product", 2500);
                    Match mUnl = Regex.Match(fbInfo, @"(?:unlocked|Device unlocked)\s*:\s*(yes|true|no|false)", RegexOptions.IgnoreCase);
                    if (!mUnl.Success)
                    {
                        mUnl = Regex.Match(fbInfo, @"(?:FB LockState|USER LockState)\s*:\s*(UNLOCKED|LOCKED)", RegexOptions.IgnoreCase);
                    }
                    Match mProd = Regex.Match(fbInfo, @"product\s*:\s*(\S+)", RegexOptions.IgnoreCase);

                    res["connected"] = true;
                    res["channel"] = "fastboot";
                    if (mProd.Success) res["model"] = mProd.Groups[1].Value.Trim();

                    if (mUnl.Success)
                    {
                        string v = mUnl.Groups[1].Value.ToLowerInvariant();
                        bool isUnl = (v == "yes" || v == "true" || v == "unlocked");
                        res["status"] = isUnl ? "unlocked" : "locked";
                        res["label"] = isUnl ? "\u0110\u00e3 Unlock Bootloader" : "\u0110ang Kh\u00f3a (Locked)";
                        res["hint"] = isUnl
                            ? "Fastboot x\u00e1c nh\u1eadn \u0111\u00e3 Unlock \u2014 n\u1ea1p \u0111\u01b0\u1ee3c m\u1ecdi ROM Fastboot (.tgz / Quốc tế / Nội địa)."
                            : "Fastboot \u0111ang kh\u00f3a \u2014 c\u1ea7n m\u1edf kh\u00f3a Bootloader tr\u01b0\u1edbc khi n\u1ea1p ROM kh\u00e1c khu v\u1ef1c ho\u1eb7c c\u00e0i TWRP.";
                    }
                    else
                    {
                        res["status"] = "unknown";
                        res["label"] = "Fastboot \u0111\u00e3 k\u1ebft n\u1ed1i";
                        res["hint"] = "M\u00e1y \u0111ang \u1edf Fastboot nh\u01b0ng h\u00e3ng kh\u00f4ng tr\u1ea3 getvar unlocked (ki\u1ec3m tra tr\u1ef1c ti\u1ebfp tr\u00ean m\u00e0n h\u00ecnh Fastboot).";
                    }
                    return res;
                }
            }

            // 3. Check Samsung Download Mode / Modem via WMI
            try
            {
                using (ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                    "SELECT Name, DeviceID, PNPClass FROM Win32_PnPEntity WHERE DeviceID LIKE '%VID_04E8%' AND Status='OK'"
                ))
                {
                bool hasSamUsb = false;
                bool hasDlMode = false;
                string modemCom = "";
                foreach (ManagementObject obj in searcher.Get())
                {
                    hasSamUsb = true;
                    string name = Convert.ToString(obj["Name"] ?? "");
                    string devId = Convert.ToString(obj["DeviceID"] ?? "").ToUpperInvariant();
                    string pnpClass = Convert.ToString(obj["PNPClass"] ?? "");
                    if (devId.Contains("PID_685D") || devId.Contains("PID_68C3") ||
                        name.IndexOf("Download Mode", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        hasDlMode = true;
                    }
                    else if (string.IsNullOrEmpty(modemCom))
                    {
                        Match mCom = Regex.Match(name, @"\((COM\d+)\)", RegexOptions.IgnoreCase);
                        if (mCom.Success && (pnpClass.Equals("Modem", StringComparison.OrdinalIgnoreCase) ||
                                             name.IndexOf("Modem", StringComparison.OrdinalIgnoreCase) >= 0))
                        {
                            modemCom = mCom.Groups[1].Value.ToUpperInvariant();
                        }
                    }
                }
                if (hasDlMode)
                {
                    string dlCom = "";
                    string mdCom = "";
                    FindSamsungComPorts(out dlCom, out mdCom);
                    Dictionary<string, string> dvif = !string.IsNullOrEmpty(dlCom) ? ReadDownloadModeDvif(dlCom) : new Dictionary<string, string>();
                    string dvModel;
                    if (dvif.TryGetValue("MODEL", out dvModel) && !string.IsNullOrEmpty(dvModel)) res["model"] = NormalizeModel(dvModel);
                    if (!string.IsNullOrEmpty(dlCom)) res["port"] = dlCom;
                    res["connected"] = true;
                    res["channel"] = "download_mode";
                    res["status"] = "check_screen";
                    res["label"] = "Xem tr\u00ean m\u00e0n h\u00ecnh Download Mode";
                    res["hint"] = "\u0110\u1ecdc d\u00f2ng OEM LOCK (OFF (U) = m\u1edf kh\u00f3a, ON (L) = \u0111ang kh\u00f3a) v\u00e0 KG STATUS tr\u00ean m\u00e0n h\u00ecnh xanh c\u1ee7a m\u00e1y.";
                    return res;
                }
                if (hasSamUsb)
                {
                    if (!string.IsNullOrEmpty(modemCom))
                    {
                        string atOut = ReadAtDevConInfo(modemCom);
                        Match mLk = Regex.Match(atOut ?? "", @"LOCK\(([^)]+)\)");
                        if (mLk.Success) res["lockTag"] = mLk.Groups[1].Value.Trim();
                    }
                    res["connected"] = true;
                    res["channel"] = "usb";
                    res["status"] = "unknown";
                    res["label"] = "C\u1ea7n b\u1eadt G\u1ee1 l\u1ed7i USB (ADB)";
                    res["hint"] = "\u0110\u00e3 th\u1ea5y c\u00e1p Samsung MTP/Modem nh\u01b0ng ch\u01b0a b\u1eadt ADB. B\u1eadt G\u1ee1 l\u1ed7i USB \u0111\u1ec3 \u0111\u1ecdc ch\u00ednh x\u00e1c Unlock Bootloader, OEM Unlock v\u00e0 Knox.";
                    return res;
                }
                }
            }
            catch { }

            return res;
        }

        private void FindSamsungComPorts(out string downloadCom, out string modemCom)
        {
            downloadCom = "";
            modemCom = "";
            try
            {
                using (ManagementObjectSearcher s1 = new ManagementObjectSearcher("SELECT AttachedTo, PNPDeviceID, Name FROM Win32_POTSModem WHERE Status='OK'"))
                {
                    foreach (ManagementObject o in s1.Get())
                    {
                        string com = Convert.ToString(o["AttachedTo"] ?? "").Trim().ToUpperInvariant();
                        string pid = Convert.ToString(o["PNPDeviceID"] ?? "").ToUpperInvariant();
                        string nm = Convert.ToString(o["Name"] ?? "");
                        if (string.IsNullOrEmpty(com)) continue;
                        if (!pid.Contains("VID_04E8") && nm.IndexOf("SAMSUNG", StringComparison.OrdinalIgnoreCase) < 0) continue;
                        if (pid.Contains("PID_685D") || pid.Contains("PID_68C3"))
                        {
                            if (string.IsNullOrEmpty(downloadCom)) downloadCom = com;
                        }
                        else if (string.IsNullOrEmpty(modemCom)) modemCom = com;
                    }
                }
            }
            catch { }

            if (!string.IsNullOrEmpty(downloadCom)) return;
            // Use fast Win32_PnPEntity query instead of Win32_SerialPort (which stalls ~5s on Bluetooth/virtual COMs)
            try
            {
                using (ManagementObjectSearcher s2 = new ManagementObjectSearcher("SELECT DeviceID, Name FROM Win32_PnPEntity WHERE Status='OK' AND (DeviceID LIKE '%VID_04E8%' OR Name LIKE '%SAMSUNG%') AND Name LIKE '%(COM%'"))
                {
                    foreach (ManagementObject o in s2.Get())
                    {
                        string pid = Convert.ToString(o["DeviceID"] ?? "").ToUpperInvariant();
                        string nm = Convert.ToString(o["Name"] ?? "");
                        Match cm = Regex.Match(nm, @"\((COM\d+)\)", RegexOptions.IgnoreCase);
                        if (!cm.Success) continue;
                        string com = cm.Groups[1].Value.ToUpperInvariant();
                        if (pid.Contains("PID_685D") || pid.Contains("PID_68C3") || nm.IndexOf("Download Mode", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            if (string.IsNullOrEmpty(downloadCom)) downloadCom = com;
                        }
                        else if (string.IsNullOrEmpty(modemCom)) modemCom = com;
                    }
                }
            }
            catch { }
        }

        private Dictionary<string, string> ReadDownloadModeDvif(string comPort)
        {
            Dictionary<string, string> empty = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(comPort)) return empty;

            lock (_flashLock)
            {
                if (_flash.running)
                {
                    return _lastDvifMap != null
                        ? new Dictionary<string, string>(_lastDvifMap, StringComparer.OrdinalIgnoreCase)
                        : empty;
                }
            }

            lock (_comLock)
            {
                if (_lastDvifMap != null && _lastDvifPort == comPort && (DateTime.UtcNow - _lastDvifTime).TotalSeconds < 3.0)
                {
                    return new Dictionary<string, string>(_lastDvifMap, StringComparer.OrdinalIgnoreCase);
                }

                Dictionary<string, string> map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                SerialPort sp = null;
                try
                {
                    sp = new SerialPort(comPort, 115200, Parity.None, 8, StopBits.One);
                    sp.ReadTimeout = 900;
                    sp.WriteTimeout = 900;
                    sp.DtrEnable = true;
                    sp.RtsEnable = true;
                    sp.Open();
                    Thread.Sleep(50);
                    try { sp.DiscardInBuffer(); } catch { }
                    byte[] cmd = Encoding.ASCII.GetBytes("DVIF");
                    sp.Write(cmd, 0, cmd.Length);

                    byte[] buf = new byte[4096];
                    int total = 0;
                    DateTime deadline = DateTime.UtcNow.AddMilliseconds(900);
                    while (DateTime.UtcNow < deadline && total < buf.Length)
                    {
                        int avail = sp.BytesToRead;
                        if (avail > 0)
                        {
                            int n = sp.Read(buf, total, Math.Min(avail, buf.Length - total));
                            total += n;
                            if (total > 10 && buf[total - 1] == 0x23) break;
                        }
                        else
                        {
                            Thread.Sleep(35);
                        }
                    }
                    if (total > 0)
                    {
                        string raw = Encoding.ASCII.GetString(buf, 0, total).Trim();
                        raw = raw.Replace("@#", "");
                        string[] parts = raw.Split(';');
                        for (int i = 0; i < parts.Length; i++)
                        {
                            int eq = parts[i].IndexOf('=');
                            if (eq > 0)
                            {
                                string k = parts[i].Substring(0, eq).Trim().ToUpperInvariant();
                                string v = parts[i].Substring(eq + 1).Trim();
                                if (!string.IsNullOrEmpty(k)) map[k] = v;
                            }
                        }
                    }
                }
                catch (Exception ex)
                {
                    LogLine("[WARN] DVIF read failed on " + comPort + ": " + ex.Message);
                }
                finally
                {
                    if (sp != null)
                    {
                        try { if (sp.IsOpen) sp.Close(); } catch { }
                        try { sp.Dispose(); } catch { }
                    }
                }

                if (map.Count > 0)
                {
                    _lastDvifPort = comPort;
                    _lastDvifTime = DateTime.UtcNow;
                    _lastDvifMap = new Dictionary<string, string>(map, StringComparer.OrdinalIgnoreCase);
                }
                return map;
            }
        }

        private Dictionary<string, object> DetectSamsung()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["connected"] = false;
            res["brand"] = "samsung";
            res["inDownloadMode"] = false;
            res["adbReady"] = false;
            res["needsDriverOrAdb"] = false;

            string downloadCom = "";
            string modemCom = "";
            FindSamsungComPorts(out downloadCom, out modemCom);
            string mtpName = "";
            List<string> pnpList = new List<string>();

            try
            {
                using (ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                    "SELECT Name, DeviceID, PNPClass FROM Win32_PnPEntity WHERE DeviceID LIKE '%VID_04E8%' AND Status='OK'"
                ))
                {
                foreach (ManagementObject obj in searcher.Get())
                {
                    string name = Convert.ToString(obj["Name"] ?? "");
                    string devId = Convert.ToString(obj["DeviceID"] ?? "").ToUpperInvariant();
                    string pnpClass = Convert.ToString(obj["PNPClass"] ?? "");
                    if (string.IsNullOrEmpty(name)) continue;
                    pnpList.Add(name + " [" + devId + "]");

                    Match mCom = Regex.Match(name, @"\((COM\d+)\)", RegexOptions.IgnoreCase);
                    string com = mCom.Success ? mCom.Groups[1].Value.ToUpperInvariant() : "";

                    if (devId.Contains("PID_685D") || devId.Contains("PID_68C3") ||
                        name.IndexOf("Download Mode", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        res["connected"] = true;
                        res["inDownloadMode"] = true;
                        if (!string.IsNullOrEmpty(com) && string.IsNullOrEmpty(downloadCom)) downloadCom = com;
                    }
                    else if (!string.IsNullOrEmpty(com) &&
                             (pnpClass.Equals("Modem", StringComparison.OrdinalIgnoreCase) ||
                              name.IndexOf("Modem", StringComparison.OrdinalIgnoreCase) >= 0))
                    {
                        res["connected"] = true;
                        if (string.IsNullOrEmpty(modemCom)) modemCom = com;
                    }
                    else
                    {
                        res["connected"] = true;
                        if (string.IsNullOrEmpty(mtpName) &&
                            name.IndexOf("Composite", StringComparison.OrdinalIgnoreCase) < 0 &&
                            name.IndexOf("USB Root", StringComparison.OrdinalIgnoreCase) < 0)
                        {
                            mtpName = name;
                        }
                        if (string.IsNullOrEmpty(mtpName)) mtpName = name;
                    }
                }
                }
            }
            catch (Exception ex)
            {
                res["wmiError"] = ex.Message;
            }

            if (!string.IsNullOrEmpty(downloadCom))
            {
                res["connected"] = true;
                res["inDownloadMode"] = true;
                res["port"] = downloadCom;
                res["mode"] = "Download Mode (Odin)";

                Dictionary<string, string> dvif = ReadDownloadModeDvif(downloadCom);
                if (dvif.Count > 0)
                {
                    res["source"] = "download-dvif";
                    string dvModel, dvSales, dvVer, dvUn, dvDid, dvCapa, dvTemp;
                    if (dvif.TryGetValue("MODEL", out dvModel) && !string.IsNullOrEmpty(dvModel))
                        res["modelCode"] = NormalizeModel(dvModel);
                    if (dvif.TryGetValue("SALES", out dvSales) && !string.IsNullOrEmpty(dvSales))
                        res["csc"] = dvSales.Trim().ToUpperInvariant();
                    if (dvif.TryGetValue("VER", out dvVer) && !string.IsNullOrEmpty(dvVer))
                    {
                        string ap = dvVer.Split('/')[0].Trim();
                        res["currentBuild"] = ap;
                        string bit = ExtractBitFromAp(ap);
                        if (!string.IsNullOrEmpty(bit)) res["bit"] = bit;
                    }
                    if (dvif.TryGetValue("UN", out dvUn) && !string.IsNullOrEmpty(dvUn))
                        res["imei"] = dvUn.Trim();
                    else if (dvif.TryGetValue("DID", out dvDid) && !string.IsNullOrEmpty(dvDid))
                        res["imei"] = dvDid.Trim();
                    if (dvif.TryGetValue("CAPA", out dvCapa) && !string.IsNullOrEmpty(dvCapa))
                        res["storage"] = dvCapa.Trim() + " GB";
                    if (dvif.TryGetValue("TMU_TEMP", out dvTemp) && !string.IsNullOrEmpty(dvTemp))
                        res["temp"] = dvTemp.Trim() + "\u00b0C";
                }
            }
            else if ((bool)res["inDownloadMode"])
            {
                res["port"] = "USB Download";
                res["mode"] = "Download Mode (Odin)";
            }

            // Layer 2: Try Samsung Modem AT+DEVCONINFO (skip if in Download Mode)
            if (!string.IsNullOrEmpty(modemCom) && !(bool)res["inDownloadMode"])
            {
                res["port"] = modemCom;
                if (!res.ContainsKey("mode")) res["mode"] = "MTP + Modem COM";
                string atOut = ReadAtDevConInfo(modemCom);
                if (!string.IsNullOrEmpty(atOut))
                {
                    Match mn = Regex.Match(atOut, @"MN\(([^)]+)\)");
                    Match aid = Regex.Match(atOut, @"AID\(([^)]+)\)");
                    Match ver = Regex.Match(atOut, @"VER\(([^)]+)\)");
                    Match imei = Regex.Match(atOut, @"IMEI\(([^)]+)\)");
                    Match sn = Regex.Match(atOut, @"SN\(([^)]+)\)");

                    if (mn.Success) res["modelCode"] = NormalizeModel(mn.Groups[1].Value);
                    if (aid.Success) res["csc"] = aid.Groups[1].Value.Trim().ToUpperInvariant();
                    if (imei.Success && !string.IsNullOrWhiteSpace(imei.Groups[1].Value))
                        res["imei"] = imei.Groups[1].Value.Trim();
                    else if (sn.Success && !string.IsNullOrWhiteSpace(sn.Groups[1].Value))
                        res["imei"] = sn.Groups[1].Value.Trim();

                    if (ver.Success)
                    {
                        string vStr = ver.Groups[1].Value.Trim();
                        string ap = vStr.Split('/')[0].Trim();
                        res["currentBuild"] = ap;
                        string bit = ExtractBitFromAp(ap);
                        if (!string.IsNullOrEmpty(bit)) res["bit"] = bit;
                    }
                }
            }

            // Layer 3: Try ADB if adb.exe exists
            ToolPaths tp = LocateTools();
            if (!string.IsNullOrEmpty(tp.adbPath))
            {
                string devList = RunCmd(tp.adbPath, "devices -l", 3000);
                string adbSerial = "";
                string adbModelProp = "";
                string sideloadSerial = "";
                string[] dlLines = devList.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mSide = Regex.Match(ln, @"^(\S+)\s+sideload\b", RegexOptions.IgnoreCase);
                    if (mSide.Success && string.IsNullOrEmpty(sideloadSerial))
                    {
                        sideloadSerial = mSide.Groups[1].Value;
                        continue;
                    }
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b(.*)$");
                    if (mDev.Success && string.IsNullOrEmpty(adbSerial))
                    {
                        adbSerial = mDev.Groups[1].Value;
                        Match mMod = Regex.Match(mDev.Groups[2].Value, @"model:(\S+)");
                        if (mMod.Success) adbModelProp = mMod.Groups[1].Value;
                    }
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    string props = RunCmd(tp.adbPath, "-s " + adbSerial + " shell \"getprop ro.product.model; echo '@@'; getprop ro.csc.sales_code; echo '@@'; getprop ril.sales_code; echo '@@'; getprop ro.bootloader; echo '@@'; getprop ro.build.version.release; echo '@@'; getprop ro.product.brand; echo '@@'; getprop ro.product.manufacturer; echo '@@'; dumpsys battery\"", 3500);
                    string[] pl = props.Split(new[] { "@@" }, StringSplitOptions.None);
                    string adbRawModel = (pl.Length >= 1 && !string.IsNullOrWhiteSpace(pl[0])) ? pl[0].Trim() : adbModelProp;
                    string adbBrandStr = pl.Length >= 6 ? pl[5].Trim() : "";
                    string adbMfrStr = pl.Length >= 7 ? pl[6].Trim() : "";
                    string identified = IdentifyAdbBrand(adbBrandStr, adbMfrStr, adbRawModel, "");
                    if (!string.IsNullOrEmpty(identified) && identified != "samsung")
                    {
                        res["connected"] = false;
                        res["brandMismatch"] = true;
                        res["detectedBrand"] = identified.ToUpperInvariant();
                        res["mismatchMsg"] = string.Format("Dang cam may {0} ({1}) qua ADB — vui long quay lai chon dung hang!", identified.ToUpperInvariant(), string.IsNullOrEmpty(adbRawModel) ? adbBrandStr : adbRawModel);
                        return res;
                    }

                    res["connected"] = true;
                    res["adbReady"] = true;
                    res["serial"] = adbSerial;
                    if (!res.ContainsKey("imei") || string.IsNullOrEmpty(Convert.ToString(res["imei"])))
                        res["imei"] = adbSerial;

                    if (pl.Length >= 1 && !string.IsNullOrWhiteSpace(pl[0]))
                    {
                        string mCode = NormalizeModel(pl[0].Trim());
                        if (!string.IsNullOrEmpty(mCode)) res["modelCode"] = mCode;
                    }
                    else if (!string.IsNullOrEmpty(adbModelProp))
                    {
                        res["modelCode"] = NormalizeModel(adbModelProp);
                    }

                    string cscVal = "";
                    if (pl.Length >= 2 && !string.IsNullOrWhiteSpace(pl[1])) cscVal = pl[1].Trim().ToUpperInvariant();
                    if (string.IsNullOrEmpty(cscVal) && pl.Length >= 3 && !string.IsNullOrWhiteSpace(pl[2])) cscVal = pl[2].Trim().ToUpperInvariant();
                    if (!string.IsNullOrEmpty(cscVal) && !res.ContainsKey("csc")) res["csc"] = cscVal;

                    if (pl.Length >= 4 && !string.IsNullOrWhiteSpace(pl[3]))
                    {
                        string bl = pl[3].Trim();
                        string bit = ExtractBitFromAp(bl);
                        if (!string.IsNullOrEmpty(bit)) res["bit"] = bit;
                    }
                    if (pl.Length >= 5 && !string.IsNullOrWhiteSpace(pl[4]))
                    {
                        res["androidVersion"] = "Android " + pl[4].Trim();
                    }
                    string batBlock = pl.Length >= 8 ? pl[7] : props;
                    Match mBat = Regex.Match(batBlock, @"level:\s*(\d+)");
                    if (mBat.Success) res["bat"] = mBat.Groups[1].Value + "%";

                    if (!res.ContainsKey("port")) res["port"] = "ADB (" + adbSerial + ")";
                    if (!(bool)res["inDownloadMode"]) res["mode"] = "ADB + MTP Ready";
                }
                else if (!(bool)res["connected"] && !string.IsNullOrEmpty(sideloadSerial))
                {
                    string slBrand = IdentifyBrandFromUsbVid(GetConnectedUsbDeviceIds(), "");
                    if (string.IsNullOrEmpty(slBrand))
                    {
                        try
                        {
                            Dictionary<string, string> miInfo = MiAssistantAdbClient.ReadDeviceInfo(sideloadSerial);
                            if (miInfo != null && miInfo.ContainsKey("device") && !string.IsNullOrEmpty(miInfo["device"]))
                            {
                                slBrand = "xiaomi";
                            }
                        }
                        catch { }
                    }
                    if (!string.IsNullOrEmpty(slBrand) && slBrand != "samsung")
                    {
                        res["brandMismatch"] = true;
                        res["detectedBrand"] = slBrand.ToUpperInvariant();
                        res["mismatchMsg"] = string.Format("Dang cam may {0} o che do Recovery Sideload — tu dong chuyen sang dung hang!", slBrand.ToUpperInvariant());
                        return res;
                    }
                }
            }

            if (!(bool)res["connected"] && !res.ContainsKey("brandMismatch") && !string.IsNullOrEmpty(tp.fastbootPath))
            {
                string fbDev = RunCmdCombined(tp.fastbootPath, "devices", 1800);
                Match fm = Regex.Match(fbDev ?? "", @"^(\S+)\s+fastboot\b", RegexOptions.IgnoreCase | RegexOptions.Multiline);
                if (fm.Success)
                {
                    string fbSer = fm.Groups[1].Value.Trim();
                    string fbInfo = RunCmdCombined(tp.fastbootPath, "-s " + fbSer + " getvar product", 1800);
                    Match mp = Regex.Match(fbInfo, @"product:\s*(\S+)", RegexOptions.IgnoreCase);
                    string fbProd = mp.Success ? mp.Groups[1].Value.Trim() : "";
                    string fbBrand = IdentifyBrandFromUsbVid(GetConnectedUsbDeviceIds(), fbProd);
                    if (string.IsNullOrEmpty(fbBrand) && _miCatalog != null && !string.IsNullOrEmpty(fbProd) && !string.IsNullOrEmpty(_miCatalog.LookupCommercialName(fbProd)))
                    {
                        fbBrand = "xiaomi";
                    }
                    if (!string.IsNullOrEmpty(fbBrand) && fbBrand != "samsung")
                    {
                        res["brandMismatch"] = true;
                        res["detectedBrand"] = fbBrand.ToUpperInvariant();
                        res["mismatchMsg"] = string.Format("Dang cam may {0} ({1}) qua Fastboot — tu dong chuyen sang dung hang!", fbBrand.ToUpperInvariant(), string.IsNullOrEmpty(fbProd) ? fbBrand : fbProd);
                        return res;
                    }
                }
            }

            if ((bool)res["connected"] && !res.ContainsKey("modelCode"))
            {
                if (!res.ContainsKey("port")) res["port"] = "USB (MTP)";
                if (!res.ContainsKey("mode")) res["mode"] = "MTP (Chua bat ADB / chua doc duoc Modem COM)";
                res["friendlyName"] = mtpName;
                res["needsDriverOrAdb"] = true;
            }

            if (!res.ContainsKey("csc") && res.ContainsKey("modelCode")) res["csc"] = "XXV";
            if (!res.ContainsKey("bat")) res["bat"] = "\u2014";
            if ((bool)res["adbReady"] || (bool)res["inDownloadMode"])
            {
                try { res["bootloader"] = CheckBootloader(); } catch { }
            }
            res["pnpDevices"] = pnpList;
            return res;
        }

        private string ReadAtDevConInfo(string comPort)
        {
            SerialPort sp = null;
            try
            {
                sp = new SerialPort(comPort, 115200, Parity.None, 8, StopBits.One);
                sp.ReadTimeout = 500;
                sp.WriteTimeout = 500;
                sp.DtrEnable = true;
                sp.RtsEnable = true;
                sp.NewLine = "\r\n";
                sp.Open();
                Thread.Sleep(60);
                try { sp.DiscardInBuffer(); sp.DiscardOutBuffer(); } catch { }
                sp.Write("AT+DEVCONINFO\r\n");
                StringBuilder sb = new StringBuilder();
                DateTime deadline = DateTime.UtcNow.AddMilliseconds(900);
                while (DateTime.UtcNow < deadline)
                {
                    try
                    {
                        string chunk = sp.ReadExisting();
                        if (!string.IsNullOrEmpty(chunk))
                        {
                            sb.Append(chunk);
                            string cur = sb.ToString();
                            if (cur.Contains("OK") || cur.Contains("ERROR")) break;
                        }
                    }
                    catch { }
                    Thread.Sleep(50);
                }
                return sb.ToString();
            }
            catch
            {
                return "";
            }
            finally
            {
                if (sp != null)
                {
                    try { if (sp.IsOpen) sp.Close(); } catch { }
                    try { sp.Dispose(); } catch { }
                }
            }
        }

        private Dictionary<string, object> CheckSamsungFw(string modelRaw, string cscRaw)
        {
            string model = NormalizeModel(modelRaw);
            string csc = string.IsNullOrWhiteSpace(cscRaw) ? "XXV" : cscRaw.Trim().ToUpperInvariant();
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["model"] = model;
            res["csc"] = csc;
            res["downloadUrl"] = string.Format("https://samfw.com/firmware/{0}/{1}", model, csc);

            if (string.IsNullOrEmpty(model))
            {
                res["error"] = "Thieu ma model SM-xxxx";
                return res;
            }

            try
            {
                string fotaUrl = string.Format("https://fota-cloud-dn.ospserver.net/firmware/{0}/{1}/version.xml", csc, model);
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(fotaUrl);
                req.Method = "GET";
                req.UserAgent = "Kies2.0_FUS";
                req.Timeout = 7000;
                req.ReadWriteTimeout = 7000;

                string xmlText = "";
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                {
                    xmlText = sr.ReadToEnd();
                }

                XmlDocument doc = new XmlDocument();
                doc.LoadXml(xmlText);
                XmlNode latestNode = doc.SelectSingleNode("//firmware/version/latest");
                if (latestNode != null && !string.IsNullOrWhiteSpace(latestNode.InnerText))
                {
                    string rawVer = latestNode.InnerText.Trim();
                    string[] parts = rawVer.Split('/');
                    string ap = parts.Length > 0 ? parts[0].Trim() : rawVer;
                    string oAttr = (latestNode.Attributes != null && latestNode.Attributes["o"] != null)
                        ? latestNode.Attributes["o"].Value : "";

                    res["ok"] = true;
                    res["source"] = "samsung-fota";
                    res["latestBuild"] = ap;
                    res["fullVersion"] = rawVer;
                    res["bit"] = ExtractBitFromAp(ap);
                    res["os"] = MapOtaOsVersion(oAttr);
                }
            }
            catch (Exception ex)
            {
                res["fotaError"] = ex.Message;
            }

            Dictionary<string, object> local = FindLocalFirmware(model, res.ContainsKey("latestBuild") ? Convert.ToString(res["latestBuild"]) : "");
            object lf;
            if (local.TryGetValue("localFile", out lf) && lf != null)
            {
                res["localFile"] = lf;
            }
            return res;
        }

        private string MapOtaOsVersion(string oAttr)
        {
            int n;
            if (int.TryParse(oAttr, out n))
            {
                if (n >= 18) return "Android 16 \u00b7 One UI 8";
                if (n == 17) return "Android 15 \u00b7 One UI 7";
                if (n == 16) return "Android 14 \u00b7 One UI 6";
                if (n == 15) return "Android 13 \u00b7 One UI 5";
                if (n == 14) return "Android 12 \u00b7 One UI 4";
            }
            return "Samsung Official FOTA";
        }

        private Dictionary<string, object> FindLocalFirmware(string modelRaw, string build)
        {
            return FindLocalFirmware(modelRaw, build, "", "");
        }

        private Dictionary<string, object> FindLocalFirmware(string modelRaw, string build, string extraDir)
        {
            return FindLocalFirmware(modelRaw, build, extraDir, "");
        }

        private Dictionary<string, object> FindLocalFirmware(string modelRaw, string build, string extraDir, string exactPath)
        {
            string model = NormalizeModel(modelRaw);
            string shortCode = model.StartsWith("SM-") ? model.Substring(3) : model;
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["model"] = model;
            res["downloading"] = false;

            if (!string.IsNullOrEmpty(exactPath))
            {
                bool exactExists = false;
                try
                {
                    if (File.Exists(exactPath))
                    {
                        FileInfo efi = new FileInfo(exactPath);
                        if (efi.Length > 0)
                        {
                            exactExists = true;
                            Dictionary<string, object> elf = new Dictionary<string, object>();
                            elf["path"] = efi.FullName;
                            elf["name"] = efi.Name;
                            elf["size"] = efi.Length;
                            res["localFile"] = elf;
                        }
                    }
                }
                catch { }
                res["exactExists"] = exactExists;
                return res;
            }

            if (string.IsNullOrEmpty(shortCode)) return res;

            List<string> dirs = new List<string>();
            if (!string.IsNullOrEmpty(extraDir)) dirs.Add(extraDir);
            if (!string.IsNullOrEmpty(_customSaveDir)) dirs.Add(_customSaveDir);
            dirs.Add(_fwDir);
            dirs.Add(_downloadsDir);
            FileInfo best = null;

            for (int dIdx = 0; dIdx < dirs.Count; dIdx++)
            {
                string dir = dirs[dIdx];
                if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) continue;
                try
                {
                    string[] files = Directory.GetFiles(dir, "*.*", SearchOption.TopDirectoryOnly);
                    for (int i = 0; i < files.Length; i++)
                    {
                        string fp = files[i];
                        string fn = Path.GetFileName(fp);
                        string upper = fn.ToUpperInvariant();
                        if (!upper.Contains(shortCode) && (string.IsNullOrEmpty(build) || !upper.Contains(build.ToUpperInvariant())))
                            continue;

                        if (upper.EndsWith(".CRDOWNLOAD") || upper.EndsWith(".PART") || upper.EndsWith(".TMP"))
                        {
                            res["downloading"] = true;
                            res["downloadingName"] = fn;
                            continue;
                        }
                        if (upper.EndsWith(".ZIP") || upper.EndsWith(".TAR.MD5"))
                        {
                            FileInfo fi = new FileInfo(fp);
                            if (fi.Length > 100 * 1024 * 1024)
                            {
                                if (best == null || fi.LastWriteTimeUtc > best.LastWriteTimeUtc)
                                {
                                    best = fi;
                                }
                            }
                        }
                    }
                }
                catch { }
            }

            if (best != null)
            {
                Dictionary<string, object> lf = new Dictionary<string, object>();
                lf["path"] = best.FullName;
                lf["name"] = best.Name;
                lf["size"] = best.Length;
                res["localFile"] = lf;
            }
            return res;
        }

        private Dictionary<string, object> PickFirmwareFile()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["cancelled"] = false;

            string selectedPath = "";
            Exception uiErr = null;
            ManualResetEvent done = new ManualResetEvent(false);

            Thread t = new Thread(delegate()
            {
                try
                {
                    using (Form owner = CreateForegroundDialogOwner())
                    using (OpenFileDialog dlg = new OpenFileDialog())
                    {
                        dlg.Title = "Chon goi Firmware Samsung (.zip hoac .tar.md5)";
                        dlg.Filter = "Firmware Samsung (*.zip;*.tar.md5;*.tar)|*.zip;*.tar.md5;*.tar|Tat ca file (*.*)|*.*";
                        dlg.InitialDirectory = Directory.Exists(_downloadsDir) ? _downloadsDir : _fwDir;
                        dlg.Multiselect = false;
                        if (dlg.ShowDialog(owner) == DialogResult.OK)
                        {
                            selectedPath = dlg.FileName;
                        }
                    }
                }
                catch (Exception ex) { uiErr = ex; }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            done.WaitOne(120000);

            if (uiErr != null)
            {
                LogLine("[WARN] PickFirmwareFile dialog failed: " + uiErr.Message);
                res["error"] = uiErr.Message;
                return res;
            }
            if (string.IsNullOrEmpty(selectedPath))
            {
                res["cancelled"] = true;
                return res;
            }
            FileInfo fi = new FileInfo(selectedPath);
            res["ok"] = true;
            res["path"] = fi.FullName;
            res["name"] = fi.Name;
            res["size"] = fi.Length;
            return res;
        }

        private Dictionary<string, object> PickSaveLocation(string suggestedName)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["cancelled"] = false;

            string rawName = string.IsNullOrWhiteSpace(suggestedName) ? "Samsung_Firmware.zip" : suggestedName.Trim();
            char[] badChars = Path.GetInvalidFileNameChars();
            for (int i = 0; i < badChars.Length; i++)
            {
                rawName = rawName.Replace(badChars[i], '_');
            }
            bool isTgz = rawName.EndsWith(".tgz", StringComparison.OrdinalIgnoreCase) || rawName.EndsWith(".tar.gz", StringComparison.OrdinalIgnoreCase);
            bool isBat = rawName.EndsWith(".bat", StringComparison.OrdinalIgnoreCase);
            if (!isTgz && !isBat && !rawName.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)) rawName += ".zip";

            string chosenPath = "";
            Exception uiErr = null;
            ManualResetEvent done = new ManualResetEvent(false);

            Thread t = new Thread(delegate()
            {
                try
                {
                    using (Form owner = CreateForegroundDialogOwner())
                    using (SaveFileDialog dlg = new SaveFileDialog())
                    {
                        dlg.Title = isTgz ? "Chon noi luu tru Firmware Xiaomi (.tgz)" : "Chon noi luu tru Firmware";
                        dlg.Filter = isTgz
                            ? "Firmware Xiaomi Fastboot (*.tgz)|*.tgz|Tat ca file (*.*)|*.*"
                            : "Firmware (*.zip)|*.zip|Tat ca file (*.*)|*.*";
                        dlg.FileName = rawName;
                        dlg.InitialDirectory = (!string.IsNullOrEmpty(_customSaveDir) && Directory.Exists(_customSaveDir))
                            ? _customSaveDir
                            : (Directory.Exists(_downloadsDir) ? _downloadsDir : _fwDir);
                        dlg.OverwritePrompt = false;
                        if (dlg.ShowDialog(owner) == DialogResult.OK)
                        {
                            chosenPath = dlg.FileName;
                        }
                    }
                }
                catch (Exception ex) { uiErr = ex; }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            done.WaitOne(120000);

            if (uiErr != null)
            {
                LogLine("[WARN] PickSaveLocation dialog failed: " + uiErr.Message);
                res["error"] = uiErr.Message;
                return res;
            }
            if (string.IsNullOrEmpty(chosenPath))
            {
                res["cancelled"] = true;
                return res;
            }
            string dir = Path.GetDirectoryName(chosenPath) ?? _fwDir;
            _customSaveDir = dir;
            try { if (!Directory.Exists(dir)) Directory.CreateDirectory(dir); } catch { }
            res["ok"] = true;
            res["path"] = chosenPath;
            res["savePath"] = chosenPath;
            res["dir"] = dir;
            res["name"] = Path.GetFileName(chosenPath);
            return res;
        }

        private Dictionary<string, object> RunDeviceAction(string action)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            if (action == "check-bootloader") return CheckBootloader();
            if (action == "info" || action == "scan") return DetectSamsung();

            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.adbPath) && string.IsNullOrEmpty(tp.fastbootPath))
            {
                res["ok"] = false;
                res["error"] = "Chua co adb.exe/fastboot.exe trong Bridge PC. Hay bam 'Cai tu dong ADB / Fastboot'.";
                return res;
            }

            string adbArgs = "";
            string fbArgs = "";
            if (action == "reboot-download") adbArgs = "reboot download";
            else if (action == "reboot-fastboot") { adbArgs = "reboot bootloader"; fbArgs = "reboot bootloader"; }
            else if (action == "reboot-system") { adbArgs = "reboot"; fbArgs = "reboot"; }
            else
            {
                res["ok"] = false;
                res["error"] = "Lenh khong ho tro: " + action;
                return res;
            }

            if (!string.IsNullOrEmpty(fbArgs) && !string.IsNullOrEmpty(tp.fastbootPath))
            {
                string fbDev = RunCmdCombined(tp.fastbootPath, "devices", 2000);
                Match fm = Regex.Match(fbDev ?? "", @"^(\S+)\s+fastboot\b", RegexOptions.IgnoreCase | RegexOptions.Multiline);
                if (fm.Success)
                {
                    string fbOut = RunCmdCombined(tp.fastbootPath, "-s " + fm.Groups[1].Value.Trim() + " " + fbArgs, 5000);
                    bool fbErr = fbOut.IndexOf("FAILED", StringComparison.OrdinalIgnoreCase) >= 0 || fbOut.IndexOf("error:", StringComparison.OrdinalIgnoreCase) >= 0;
                    res["ok"] = !fbErr;
                    res["action"] = action;
                    res["output"] = fbOut.Trim();
                    if (fbErr) res["error"] = fbOut.Trim();
                    return res;
                }
            }

            if (string.IsNullOrEmpty(tp.adbPath))
            {
                res["ok"] = false;
                res["error"] = "Chua co adb.exe trong Bridge PC. Hay bam 'Cai tu dong ADB / Fastboot'.";
                return res;
            }
            string devList = RunCmd(tp.adbPath, "devices", 2000);
            string adbSer = "";
            foreach (string rawLn in (devList ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string ln = rawLn.Trim();
                if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                Match dm = Regex.Match(ln, @"^(\S+)\s+device\b");
                if (dm.Success) { adbSer = dm.Groups[1].Value.Trim(); break; }
            }
            if (string.IsNullOrEmpty(adbSer))
            {
                res["ok"] = false;
                res["error"] = "Chua thay thiet bi ADB san sang (hay bat Go loi USB hoac cho phep uy quyen tren dien thoai).";
                return res;
            }
            string outTxt = RunCmdCombined(tp.adbPath, "-s " + adbSer + " " + adbArgs, 5000);
            bool hasErr = outTxt.IndexOf("error:", StringComparison.OrdinalIgnoreCase) >= 0 ||
                          outTxt.IndexOf("no devices", StringComparison.OrdinalIgnoreCase) >= 0 ||
                          outTxt.IndexOf("unauthorized", StringComparison.OrdinalIgnoreCase) >= 0 ||
                          outTxt.IndexOf("offline", StringComparison.OrdinalIgnoreCase) >= 0;
            res["ok"] = !hasErr;
            res["action"] = action;
            res["output"] = outTxt.Trim();
            if (hasErr) res["error"] = outTxt.Trim();
            return res;
        }

        private void AddFlashLog(string msg)
        {
            lock (_flashLock)
            {
                _flash.logs.Add(msg);
                if (_flash.logs.Count > 200) _flash.logs.RemoveAt(0);
            }
            Console.WriteLine("[FLASH] " + msg);
        }

        private Dictionary<string, object> StartSamsungFlash(Dictionary<string, object> body)
        {
            if (IsBackupBusy())
            {
                Dictionary<string, object> busyErr = new Dictionary<string, object>();
                busyErr["ok"] = false;
                busyErr["error"] = "Dang chay Sao luu / Khoi phuc du lieu — hay doi xong hoac bam Dung truoc khi nap ROM.";
                return busyErr;
            }
            string model = NormalizeModel(GetStr(body, "model"));
            string build = GetStr(body, "build");
            string dataMode = GetStr(body, "dataMode");
            string localPath = GetStr(body, "localPath");

            if (string.IsNullOrEmpty(localPath) || !File.Exists(localPath))
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false;
                err["error"] = "Khong tim thay file ROM Samsung hop le tren may tinh.";
                return err;
            }

            lock (_flashLock)
            {
                if (_flash.running)
                {
                    Dictionary<string, object> busy = new Dictionary<string, object>();
                    busy["ok"] = false;
                    busy["error"] = "Dang co tien trinh Up ROM chay.";
                    return busy;
                }
                _flash = new FlashJobState();
                _flash.running = true;
                _flash.model = model;
                _flash.build = build;
                _flash.dataMode = dataMode;
                _flash.stageIdx = 0;
                _flash.partIdx = -1;
                _flash.pct = 5;
                _flash.pctExact = 5.0;
                _flash.stageMsg = "Dang kiem tra file ROM tren may tinh...";
                _flash.startedAtMs = NowUnixMs();
                _flash.updatedAtMs = _flash.startedAtMs;
            }

            Task.Run(delegate { ExecuteFlashPipeline(model, build, dataMode, localPath); });

            Dictionary<string, object> ok = new Dictionary<string, object>();
            ok["ok"] = true;
            ok["started"] = true;
            return ok;
        }

        private void ExecuteFlashPipeline(string model, string build, string dataMode, string localPath)
        {
            try
            {
                if (string.IsNullOrEmpty(localPath) || !File.Exists(localPath))
                {
                    FailFlash("Khong tim thay file ROM tren may tinh: " + localPath);
                    return;
                }

                AddFlashLog("Buoc 1/5: Kiem tra file ROM " + Path.GetFileName(localPath));
                bool preHasAp = false;
                bool preHasNormalCsc = false;
                bool preHasHomeCsc = false;
                if (localPath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                {
                    try
                    {
                        using (ZipArchive za = ZipFile.OpenRead(localPath))
                        {
                            for (int zi = 0; zi < za.Entries.Count; zi++)
                            {
                                string en = za.Entries[zi].Name;
                                if (string.IsNullOrEmpty(en)) continue;
                                if (!en.EndsWith(".tar", StringComparison.OrdinalIgnoreCase) && !en.EndsWith(".tar.md5", StringComparison.OrdinalIgnoreCase)) continue;
                                if (en.StartsWith("AP_", StringComparison.OrdinalIgnoreCase)) preHasAp = true;
                                else if (en.StartsWith("HOME_CSC_", StringComparison.OrdinalIgnoreCase)) preHasHomeCsc = true;
                                else if (en.StartsWith("CSC_", StringComparison.OrdinalIgnoreCase)) preHasNormalCsc = true;
                            }
                        }
                    }
                    catch (Exception zex)
                    {
                        FailFlash("File ZIP ROM Samsung khong hop le: " + zex.Message);
                        return;
                    }
                }
                else
                {
                    string preDir = Path.GetDirectoryName(localPath) ?? "";
                    preHasAp = !string.IsNullOrEmpty(FindTarPrefix(preDir, "AP_"));
                    preHasNormalCsc = !string.IsNullOrEmpty(FindTarPrefix(preDir, "CSC_"));
                    preHasHomeCsc = !string.IsNullOrEmpty(FindTarPrefix(preDir, "HOME_CSC_"));
                }
                if (!preHasAp)
                {
                    FailFlash("Khong tim thay file AP_*.tar.md5 trong goi ROM: " + Path.GetFileName(localPath));
                    return;
                }
                if (dataMode == "wipe" && !preHasNormalCsc)
                {
                    FailFlash("Goi ROM khong co file CSC_*.tar.md5 de chay trang (chi co " + (preHasHomeCsc ? "HOME_CSC_" : "AP_") + "). Hay chon 'Giu du lieu' hoac dung goi ROM day du 5 file.");
                    return;
                }
                if (dataMode != "wipe" && !preHasHomeCsc && preHasNormalCsc)
                {
                    FailFlash("Goi ROM khong co file HOME_CSC_*.tar.md5 de giu du lieu (chi co CSC_ se xoa sach may). Hay chon 'Chay trang' hoac dung goi ROM day du 5 file.");
                    return;
                }
                SetFlashProgress(0, -1, 10, "—", "Dang kiem tra cong Download Mode...");

                // Stage 1: Ensure Download Mode
                Dictionary<string, object> dev = DetectSamsung();
                bool inDl = dev.ContainsKey("inDownloadMode") && (bool)dev["inDownloadMode"];
                if (!inDl)
                {
                    ToolPaths tp = LocateTools();
                    bool adbOk = dev.ContainsKey("adbReady") && (bool)dev["adbReady"] && !string.IsNullOrEmpty(tp.adbPath);
                    if (adbOk)
                    {
                        string adbSer = dev.ContainsKey("serial") ? Convert.ToString(dev["serial"] ?? "") : "";
                        AddFlashLog("Dang tu dong khoi dong dien thoai vao Download Mode qua ADB...");
                        SetFlashProgress(1, 0, 16, "—", "Dang chuyen may vao Download Mode (ADB)...");
                        RunCmd(tp.adbPath, (string.IsNullOrEmpty(adbSer) ? "" : ("-s " + adbSer + " ")) + "reboot download", 4000);
                    }
                    else
                    {
                        AddFlashLog("Dang cho dien thoai vao Download Mode (Tat nguon -> Giu Vol+ va Vol- -> Cam cap)...");
                        SetFlashProgress(1, 0, 16, "—", "Cho cam may o che do Download Mode...");
                    }

                    DateTime waitEnd = DateTime.UtcNow.AddSeconds(adbOk ? 30 : 45);
                    while (DateTime.UtcNow < waitEnd)
                    {
                        if (_flash.aborted) { MarkAborted(); return; }
                        Thread.Sleep(1100);
                        Dictionary<string, object> cur = DetectSamsung();
                        if (cur.ContainsKey("inDownloadMode") && (bool)cur["inDownloadMode"])
                        {
                            inDl = true;
                            AddFlashLog("Da nhan Download Mode tai cong: " + Convert.ToString(cur["port"]));
                            break;
                        }
                    }
                    if (!inDl)
                    {
                        FailFlash("Het thoi gian cho Download Mode. Hay dua may vao Download Mode roi bam Bat dau lai.");
                        return;
                    }
                }
                else
                {
                    AddFlashLog("May dang san sang o Download Mode (" + Convert.ToString(dev["port"]) + ").");
                }

                if (_flash.aborted) { MarkAborted(); return; }

                // Stage 2: Streaming ZIP extraction with live per-byte progress (5% -> 32%, partIdx = -1)
                string folderName = Regex.Replace((model + "_" + (string.IsNullOrEmpty(build) ? "STOCK" : build)), @"[^A-Za-z0-9_\-\.]", "_");
                string targetWork = Path.Combine(_workDir, folderName);
                Directory.CreateDirectory(targetWork);

                if (localPath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                {
                    AddFlashLog("Gi\u1ea3i n\u00e9n " + Path.GetFileName(localPath) + " -> " + targetWork);
                    bool extractedOk = FirmwareZipExtractor.ExtractWithProgress(
                        localPath,
                        targetWork,
                        dataMode,
                        delegate { return _flash.aborted; },
                        delegate(double pctExact, string spd, string msg, string detail, long doneB, long totalB, double subPct)
                        {
                            SetFlashProgressEx(2, -1, pctExact, spd, msg, detail, doneB, totalB, subPct);
                        },
                        delegate(string lmsg) { AddFlashLog(lmsg); }
                    );
                    if (!extractedOk || _flash.aborted)
                    {
                        MarkAborted();
                        return;
                    }
                }
                else
                {
                    targetWork = Path.GetDirectoryName(localPath);
                    SetFlashProgressEx(2, -1, 32.0, "0 MB/s", "\u0110\u00e3 ch\u1ecdn tr\u1ef1c ti\u1ebfp file TAR/MD5", "S\u1eb5n s\u00e0ng ki\u1ec3m tra c\u1ea5u tr\u00fac ROM", 0, 0, 100.0);
                }

                string blFile = FindTarPrefix(targetWork, "BL_");
                string apFile = FindTarPrefix(targetWork, "AP_");
                string cpFile = FindTarPrefix(targetWork, "CP_");
                string normalCsc = FindTarPrefix(targetWork, "CSC_");
                string homeCsc = FindTarPrefix(targetWork, "HOME_CSC_");
                string cscFile = null;
                if (dataMode == "wipe")
                {
                    if (string.IsNullOrEmpty(normalCsc))
                    {
                        FailFlash("Goi ROM khong co file CSC_*.tar.md5 de chay trang (chi co " + (string.IsNullOrEmpty(homeCsc) ? "AP_" : "HOME_CSC_") + "). Hay chon 'Giu du lieu' hoac dung goi ROM day du 5 file.");
                        return;
                    }
                    cscFile = normalCsc;
                }
                else
                {
                    if (string.IsNullOrEmpty(homeCsc) && !string.IsNullOrEmpty(normalCsc))
                    {
                        FailFlash("Goi ROM khong co file HOME_CSC_*.tar.md5 de giu du lieu (chi co CSC_ se xoa sach may). Hay chon 'Chay trang' hoac dung goi ROM day du 5 file.");
                        return;
                    }
                    cscFile = homeCsc;
                }

                if (string.IsNullOrEmpty(apFile))
                {
                    FailFlash("Khong tim thay file AP_*.tar.md5 sau khi giai nen trong: " + targetWork);
                    return;
                }

                AddFlashLog("\u0110\u00e3 chu\u1ea9n b\u1ecb xong ph\u00e2n v\u00f9ng: BL=" + SafeName(blFile) + " | AP=" + SafeName(apFile) + " | CP=" + SafeName(cpFile) + " | CSC=" + SafeName(cscFile));

                // Stage 3: Native Odin/Loke C# Engine (no external odin4.exe required)
                string dlCom = "";
                string mdCom = "";
                FindSamsungComPorts(out dlCom, out mdCom);
                if (string.IsNullOrEmpty(dlCom))
                {
                    FailFlash("Khong tim thay cong COM Download Mode cua Samsung. Kiem tra lai cap USB / Driver Samsung!");
                    return;
                }

                AddFlashLog("K\u1ebft n\u1ed1i l\u00f5i n\u1ea1p Odin/Loke t\u00edch h\u1ee3p s\u1eb5n qua " + dlCom + "...");
                SetFlashProgressEx(3, 0, 32.0, "\u2014", "\u0110ang b\u1eaft tay Odin/Loke & \u0111\u1ecdc b\u1ea3ng ph\u00e2n v\u00f9ng PIT (" + dlCom + ")...", "B\u01b0\u1edbc PIT tr\u00ean thi\u1ebft b\u1ecb", 0, 0, 0);

                lock (_comLock)
                {
                    using (SerialOdinTransport transport = new SerialOdinTransport(dlCom))
                    {
                        OdinLokeClient client = new OdinLokeClient(transport, delegate(string msg) { AddFlashLog(msg); });
                        client.Handshake();
                        client.BeginSession();
                        PitData pitData = client.DumpPit();

                        SetFlashProgressEx(3, 0, 33.0, "\u2014", string.Format("\u0110\u00e3 \u0111\u1ecdc PIT ({0} ph\u00e2n v\u00f9ng) \u2014 \u0111ang qu\u00e9t c\u1ea5u tr\u00fac g\u00f3i ROM...", pitData.EntryCount), "\u0110ang \u0111\u1ecdc header BL/AP/CP/CSC...", 0, 0, 0);

                        List<NativeFlashWorkItem> flashQueue = new List<NativeFlashWorkItem>();
                        string[] slotNames = new[] { "BL", "AP", "CP", "CSC" };
                        string[] slotTars = new[] { blFile, apFile, cpFile, cscFile };
                        int[] slotPartIdx = new[] { 1, 2, 3, 4 };

                        long scanTotalRaw = 0;
                        for (int si = 0; si < slotTars.Length; si++)
                        {
                            if (!string.IsNullOrEmpty(slotTars[si]) && File.Exists(slotTars[si]))
                            {
                                scanTotalRaw += Math.Max(1L, new FileInfo(slotTars[si]).Length);
                            }
                        }
                        if (scanTotalRaw <= 0) scanTotalRaw = 1;
                        long scanSlotBase = 0;

                        for (int si = 0; si < slotTars.Length; si++)
                        {
                            if (_flash.aborted) { try { client.EndSession(false); } catch { } MarkAborted(); return; }
                            string tPath = slotTars[si];
                            if (string.IsNullOrEmpty(tPath) || !File.Exists(tPath)) continue;
                            long tarSize = Math.Max(1L, new FileInfo(tPath).Length);
                            using (FileStream fs = new FileStream(tPath, FileMode.Open, FileAccess.Read, FileShare.Read))
                            {
                                List<TarEntryInfo> entries = TarArchiveScanner.Scan(fs, tPath);
                                for (int ei = 0; ei < entries.Count; ei++)
                                {
                                    if (_flash.aborted) { try { client.EndSession(false); } catch { } MarkAborted(); return; }
                                    TarEntryInfo ent = entries[ei];
                                    long curRaw = scanSlotBase + Math.Min(tarSize, ent.DataOffset + ent.RawSize);
                                    double scanFrac = Math.Min(1.0, (double)curRaw / (double)scanTotalRaw);
                                    double scanPct = 33.0 + scanFrac * 5.0;
                                    SetFlashProgressEx(
                                        3,
                                        0,
                                        scanPct,
                                        "\u2014",
                                        string.Format("\u0110ang ki\u1ec3m tra [{0}] {1} ({2}/{3})...", slotNames[si], ent.CleanName, ei + 1, entries.Count),
                                        string.Format("{0} / {1} (Qu\u00e9t c\u1ea5u tr\u00fac TAR/LZ4)", FirmwareZipExtractor.FormatSize(curRaw), FirmwareZipExtractor.FormatSize(scanTotalRaw)),
                                        curRaw,
                                        scanTotalRaw,
                                        scanFrac * 100.0
                                    );

                                    if (dataMode != "wipe" &&
                                        ent.CleanName.Equals("userdata.img", StringComparison.OrdinalIgnoreCase))
                                    {
                                        AddFlashLog("An toan du lieu (HOME_CSC): bo qua userdata.img.");
                                        continue;
                                    }

                                    PitEntry matchedPit = null;
                                    for (int pi = 0; pi < pitData.Entries.Count; pi++)
                                    {
                                        PitEntry pe = pitData.Entries[pi];
                                        if (!string.IsNullOrEmpty(pe.FlashFilename) &&
                                            pe.FlashFilename.Equals(ent.CleanName, StringComparison.OrdinalIgnoreCase))
                                        {
                                            matchedPit = pe;
                                            break;
                                        }
                                    }
                                    if (matchedPit == null) continue;
                                    if (dataMode != "wipe" &&
                                        matchedPit.PartitionName.Equals("USERDATA", StringComparison.OrdinalIgnoreCase))
                                    {
                                        AddFlashLog("An toan du lieu (HOME_CSC): bo qua phan vung USERDATA.");
                                        continue;
                                    }

                                    long realLen = ent.RawSize;
                                    if (ent.IsLz4)
                                    {
                                        using (SubStream sub = new SubStream(fs, ent.DataOffset, ent.RawSize))
                                        {
                                            long lzBase = scanSlotBase + ent.DataOffset;
                                            realLen = Lz4FrameStream.GetUncompressedLength(
                                                sub,
                                                delegate { return _flash.aborted; },
                                                delegate(long rawDone)
                                                {
                                                    long rPos = Math.Min(scanTotalRaw, lzBase + rawDone);
                                                    double f2 = Math.Min(1.0, (double)rPos / (double)scanTotalRaw);
                                                    SetFlashProgressEx(
                                                        3,
                                                        0,
                                                        33.0 + f2 * 5.0,
                                                        "\u2014",
                                                        string.Format("\u0110ang \u0111\u1ecdc k\u00edch th\u01b0\u1edbc LZ4 [{0}] {1}...", slotNames[si], ent.CleanName),
                                                        FirmwareZipExtractor.FormatSize(rPos) + " / " + FirmwareZipExtractor.FormatSize(scanTotalRaw),
                                                        rPos,
                                                        scanTotalRaw,
                                                        f2 * 100.0
                                                    );
                                                }
                                            );
                                        }
                                    }

                                    NativeFlashWorkItem wi = new NativeFlashWorkItem();
                                    wi.SlotName = slotNames[si];
                                    wi.PartIdx = slotPartIdx[si];
                                    wi.TarPath = tPath;
                                    wi.Entry = ent;
                                    wi.Pit = matchedPit;
                                    wi.UncompressedSize = realLen;
                                    flashQueue.Add(wi);
                                }
                            }
                            scanSlotBase += tarSize;
                        }

                        if (flashQueue.Count == 0)
                        {
                            try { client.EndSession(false); } catch { }
                            FailFlash("Khong khop duoc phan vung nao giua file ROM va bang PIT cua may!");
                            return;
                        }

                        long grandTotal = 0;
                        for (int qi = 0; qi < flashQueue.Count; qi++) grandTotal += flashQueue[qi].UncompressedSize;
                        AddFlashLog(string.Format("S\u1eb5n s\u00e0ng n\u1ea1p {0} ph\u00e2n v\u00f9ng (t\u1ed5ng {1}).", flashQueue.Count, FirmwareZipExtractor.FormatSize(grandTotal)));
                        client.SetTotalBytes(grandTotal);

                        long grandSentBase = 0;
                        Stopwatch sw = Stopwatch.StartNew();
                        DateTime winStart = DateTime.UtcNow;
                        long winBaseBytes = 0;
                        double lastMbps = 0;
                        DateTime lastUiUpdate = DateTime.MinValue;

                        for (int qi = 0; qi < flashQueue.Count; qi++)
                        {
                            if (_flash.aborted)
                            {
                                try { client.EndSession(false); } catch { }
                                MarkAborted();
                                return;
                            }

                            NativeFlashWorkItem item = flashQueue[qi];
                            AddFlashLog(string.Format("[{0}] \u0110ang n\u1ea1p {1} -> {2} ({3})...", item.SlotName, item.Entry.CleanName, item.Pit.PartitionName, FirmwareZipExtractor.FormatSize(item.UncompressedSize)));

                            double startPct = grandTotal > 0 ? Math.Min(97.0, 38.0 + (59.0 * (double)grandSentBase) / (double)grandTotal) : 38.0;
                            string startSpd = lastMbps > 0 ? string.Format(CultureInfo.InvariantCulture, "{0:0.#} MB/s", lastMbps) : "\u0110ang n\u1ea1p...";
                            SetFlashProgressEx(
                                3,
                                item.PartIdx,
                                startPct,
                                startSpd,
                                string.Format("\u0110ang n\u1ea1p [{0}] {1} ({2}/{3}) \u00b7 0%", item.SlotName, item.Pit.PartitionName, qi + 1, flashQueue.Count),
                                string.Format("0 B / {0} \u00b7 T\u1ed5ng {1} / {2}", FirmwareZipExtractor.FormatSize(item.UncompressedSize), FirmwareZipExtractor.FormatSize(grandSentBase), FirmwareZipExtractor.FormatSize(grandTotal)),
                                grandSentBase,
                                grandTotal,
                                0
                            );
                            lastUiUpdate = DateTime.UtcNow;

                            using (FileStream fs = new FileStream(item.TarPath, FileMode.Open, FileAccess.Read, FileShare.Read))
                            using (SubStream sub = new SubStream(fs, item.Entry.DataOffset, item.Entry.RawSize))
                            {
                                Stream payload = item.Entry.IsLz4 ? (Stream)new Lz4FrameStream(sub) : (Stream)sub;
                                try
                                {
                                    bool okPart = client.FlashPartition(
                                        payload,
                                        item.UncompressedSize,
                                        item.Pit,
                                        delegate { return _flash.aborted; },
                                        delegate(long sentPart, long totalPart)
                                        {
                                            long curTotal = grandSentBase + sentPart;
                                            DateTime now = DateTime.UtcNow;
                                            double winSec = (now - winStart).TotalSeconds;
                                            if (winSec >= 1.0)
                                            {
                                                lastMbps = ((double)(curTotal - winBaseBytes) / 1048576.0) / winSec;
                                                winStart = now;
                                                winBaseBytes = curTotal;
                                            }
                                            if ((now - lastUiUpdate).TotalMilliseconds < 150 && sentPart < totalPart) return;
                                            lastUiUpdate = now;
                                            double pctExact = grandTotal > 0 ? (38.0 + (59.0 * (double)curTotal) / (double)grandTotal) : 60.0;
                                            if (pctExact > 97.0) pctExact = 97.0;
                                            double partPct = totalPart > 0 ? Math.Min(100.0, (100.0 * (double)sentPart) / (double)totalPart) : 100.0;
                                            double instMbps = lastMbps > 0 ? lastMbps : (((double)curTotal / 1048576.0) / Math.Max(0.2, sw.Elapsed.TotalSeconds));
                                            SetFlashProgressEx(
                                                3,
                                                item.PartIdx,
                                                pctExact,
                                                string.Format(CultureInfo.InvariantCulture, "{0:0.#} MB/s", instMbps),
                                                string.Format("\u0110ang n\u1ea1p [{0}] {1} ({2}/{3}) \u00b7 {4:0.#}%", item.SlotName, item.Pit.PartitionName, qi + 1, flashQueue.Count, partPct),
                                                string.Format("{0} / {1} \u00b7 T\u1ed5ng {2} / {3}", FirmwareZipExtractor.FormatSize(sentPart), FirmwareZipExtractor.FormatSize(totalPart), FirmwareZipExtractor.FormatSize(curTotal), FirmwareZipExtractor.FormatSize(grandTotal)),
                                                curTotal,
                                                grandTotal,
                                                partPct
                                            );
                                        }
                                    );
                                    if (!okPart || _flash.aborted)
                                    {
                                        try { client.EndSession(false); } catch { }
                                        MarkAborted();
                                        return;
                                    }
                                }
                                finally
                                {
                                    if (item.Entry.IsLz4) { try { payload.Dispose(); } catch { } }
                                }
                            }
                            grandSentBase += item.UncompressedSize;
                        }

                        SetFlashProgressEx(3, 5, 97.5, "0 MB/s", "\u0110ang ho\u00e0n t\u1ea5t phi\u00ean & kh\u1edfi \u0111\u1ed9ng l\u1ea1i m\u00e1y...", "\u0110ang g\u1eedi l\u1ec7nh EndSession / Reboot...", grandTotal, grandTotal, 100.0);
                        client.EndSession(true);
                    }
                }

                lock (_flashLock)
                {
                    _flash.running = false;
                    _flash.done = true;
                    _flash.pass = true;
                    _flash.stageIdx = 4;
                    _flash.partIdx = 6;
                    _flash.pct = 100;
                    _flash.pctExact = 100.0;
                    _flash.speed = "0 MB/s";
                    _flash.stageMsg = "Ho\u00e0n t\u1ea5t n\u1ea1p Firmware Samsung (PASS!)";
                    _flash.detail = "\u0110\u00e3 n\u1ea1p xong 100% — thi\u1ebft b\u1ecb \u0111ang kh\u1edfi \u0111\u1ed9ng l\u1ea1i";
                    _flash.subPct = 100.0;
                    _flash.finishedAtMs = NowUnixMs();
                    _flash.updatedAtMs = _flash.finishedAtMs;
                }
                AddFlashLog("PASS! \u0110\u00e3 n\u1ea1p xong Firmware v\u00e0 kh\u1edfi \u0111\u1ed9ng l\u1ea1i m\u00e1y.");
            }
            catch (Exception ex)
            {
                FailFlash("Loi he thong khi chay flash: " + ex.Message);
            }
        }

        private string FindTarPrefix(string dir, string prefix)
        {
            try
            {
                string[] files = Directory.GetFiles(dir, "*.tar*");
                for (int i = 0; i < files.Length; i++)
                {
                    if (Path.GetFileName(files[i]).StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                        return files[i];
                }
            }
            catch { }
            return null;
        }

        private string SafeName(string p) { return string.IsNullOrEmpty(p) ? "-" : Path.GetFileName(p); }

        private static readonly DateTime EPOCH_UTC = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);

        private static long NowUnixMs()
        {
            return (long)(DateTime.UtcNow - EPOCH_UTC).TotalMilliseconds;
        }

        private void SetFlashProgress(int stage, int part, int pct, string spd, string msg)
        {
            SetFlashProgressEx(stage, part, (double)pct, spd, msg, "", 0, 0, 0);
        }

        private void SetFlashProgressEx(int stage, int part, double pctExact, string spd, string msg, string detail, long bytesDone, long bytesTotal, double subPct)
        {
            if (pctExact < 0) pctExact = 0;
            if (pctExact > 100) pctExact = 100;
            lock (_flashLock)
            {
                _flash.stageIdx = stage;
                _flash.partIdx = part;
                _flash.pctExact = Math.Round(pctExact, 1);
                _flash.pct = (int)Math.Round(pctExact);
                _flash.speed = spd;
                _flash.stageMsg = msg;
                _flash.detail = detail ?? "";
                _flash.bytesDone = bytesDone;
                _flash.bytesTotal = bytesTotal;
                _flash.subPct = Math.Round(subPct, 1);
                _flash.updatedAtMs = NowUnixMs();
            }
        }

        private void FailFlash(string err)
        {
            lock (_flashLock)
            {
                _flash.running = false;
                _flash.done = true;
                _flash.pass = false;
                _flash.error = err;
                _flash.stageMsg = err;
                _flash.finishedAtMs = NowUnixMs();
                _flash.updatedAtMs = _flash.finishedAtMs;
            }
            AddFlashLog("LOI: " + err);
        }

        private void MarkAborted()
        {
            lock (_flashLock)
            {
                _flash.running = false;
                _flash.done = true;
                _flash.pass = false;
                _flash.error = "Da dung theo yeu cau nguoi dung.";
                _flash.stageMsg = "Da dung tien trinh";
                _flash.finishedAtMs = NowUnixMs();
                _flash.updatedAtMs = _flash.finishedAtMs;
            }
        }

        private Dictionary<string, object> GetFlashStatus()
        {
            lock (_flashLock)
            {
                Dictionary<string, object> res = new Dictionary<string, object>();
                res["running"] = _flash.running;
                res["done"] = _flash.done;
                res["pass"] = _flash.pass;
                res["error"] = _flash.error;
                res["model"] = _flash.model;
                res["build"] = _flash.build;
                res["dataMode"] = _flash.dataMode;
                res["stageIdx"] = _flash.stageIdx;
                res["partIdx"] = _flash.partIdx;
                res["pct"] = _flash.pct;
                res["pctExact"] = _flash.pctExact;
                res["speed"] = _flash.speed;
                res["stageMsg"] = _flash.stageMsg;
                res["detail"] = _flash.detail;
                res["bytesDone"] = _flash.bytesDone;
                res["bytesTotal"] = _flash.bytesTotal;
                res["subPct"] = _flash.subPct;
                res["startedAtMs"] = _flash.startedAtMs;
                res["finishedAtMs"] = _flash.finishedAtMs;
                res["updatedAtMs"] = _flash.updatedAtMs;
                res["logs"] = _flash.logs.ToArray();
                return res;
            }
        }

        private Dictionary<string, object> ClearFlashState()
        {
            bool cleared = false;
            lock (_flashLock)
            {
                if (!_flash.running)
                {
                    _flash = new FlashJobState();
                    cleared = true;
                }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["cleared"] = cleared;
            return res;
        }

        private Dictionary<string, object> AbortFlash()
        {
            lock (_flashLock)
            {
                _flash.aborted = true;
                if (_flash.activeProc != null)
                {
                    try { _flash.activeProc.Kill(); } catch { }
                }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        private Dictionary<string, object> StartSetupAdb()
        {
            lock (_setupLock)
            {
                if (_setupRunning)
                {
                    Dictionary<string, object> b = new Dictionary<string, object>();
                    b["ok"] = true;
                    b["status"] = _setupStatus;
                    return b;
                }
                _setupRunning = true;
                _setupStatus = "downloading";
            }

            Task.Run(delegate()
            {
                try
                {
                    if (!Directory.Exists(_sharedToolsDir)) Directory.CreateDirectory(_sharedToolsDir);
                    string zipPath = Path.Combine(_sharedToolsDir, "platform-tools-latest-windows.zip");
                    using (WebClient wc = new WebClient())
                    {
                        wc.DownloadFile("https://dl.google.com/android/repository/platform-tools-latest-windows.zip", zipPath);
                    }
                    string ptDir = Path.Combine(_sharedToolsDir, "platform-tools");
                    if (Directory.Exists(ptDir)) { try { Directory.Delete(ptDir, true); } catch { } }
                    ZipFile.ExtractToDirectory(zipPath, _sharedToolsDir);
                    try { File.Delete(zipPath); } catch { }
                    lock (_setupLock) { _setupStatus = "ready"; }
                    LogLine("[OK] Da cai dat co dinh Google Platform-Tools (ADB & Fastboot) vao: " + _sharedToolsDir);
                }
                catch (Exception ex)
                {
                    lock (_setupLock) { _setupStatus = "error:" + ex.Message; }
                    LogLine("[ERR] Setup ADB failed: " + ex.Message);
                }
                finally
                {
                    lock (_setupLock) { _setupRunning = false; }
                }
            });

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["status"] = "downloading";
            return res;
        }

        public static Dictionary<string, object> GetDriverInstallPlan(string brand)
        {
            string b = (brand ?? "").Trim().ToLowerInvariant();
            if (b != "samsung" && b != "xiaomi" && b != "oppo" && b != "realme" && b != "vivo" && b != "honor")
            {
                b = "xiaomi";
            }

            Dictionary<string, object> plan = new Dictionary<string, object>();
            plan["brand"] = b;
            plan["fallbackUrls"] = new string[0];
            plan["fallbackKind"] = "";
            plan["silentArgs"] = "";

            if (b == "samsung")
            {
                plan["label"] = "Samsung";
                plan["detectKey"] = "samsungUsb";
                plan["kind"] = "cab_pnputil";
                plan["urls"] = new string[] {
                    "https://catalog.s.download.windowsupdate.com/d/msdownload/update/driver/drvs/2026/05/4e856706-1b86-40c9-a423-f91d7d705817_8f6e9f3ca9b1f1b44a86cb70216ee23a63008659.cab"
                };
                plan["fallbackKind"] = "exe_silent";
                plan["fallbackUrls"] = new string[] {
                    "https://developer.samsung.com/SDP/file/a2fcaf64-7aa3-49f7-b06f-9e646590d528"
                };
                plan["silentArgs"] = "/S";
                return plan;
            }
            if (b == "oppo" || b == "realme")
            {
                plan["label"] = b == "realme" ? "Realme / OPPO" : "OPPO / Realme";
                plan["detectKey"] = b == "realme" ? "realmeUsb" : "oppoUsb";
                plan["kind"] = "zip_pnputil";
                plan["urls"] = new string[] {
                    "https://github.com/aniketlab/DriverHub/releases/download/engine-assets/driverhub-google_usb.zip",
                    "https://github.com/aniketlab/DriverHub/releases/download/engine-assets/driverhub-qualcomm_9008.zip",
                    "https://github.com/aniketlab/DriverHub/releases/download/engine-assets/driverhub-mtk.zip"
                };
                return plan;
            }
            if (b == "vivo")
            {
                plan["label"] = "Vivo";
                plan["detectKey"] = "vivoUsb";
                plan["kind"] = "exe_silent";
                plan["urls"] = new string[] {
                    "https://archive.org/download/vivo_usb_driver/vivo_usb_driver.exe"
                };
                plan["silentArgs"] = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-";
                return plan;
            }
            if (b == "honor")
            {
                plan["label"] = "Honor / Huawei";
                plan["detectKey"] = "honorUsb";
                plan["kind"] = "zip_pnputil";
                plan["urls"] = new string[] {
                    "https://raw.githubusercontent.com/gsmusbdrivers/usbdrivers/master/Huawei-USB-Drivers-HiSuite.zip"
                };
                return plan;
            }

            plan["label"] = "Xiaomi";
            plan["detectKey"] = "xiaomiUsb";
            plan["kind"] = "zip_pnputil";
            plan["urls"] = new string[] {
                "https://github.com/aniketlab/DriverHub/releases/download/engine-assets/driverhub-google_usb.zip"
            };
            plan["fallbackKind"] = "zip_pnputil";
            plan["fallbackUrls"] = new string[] {
                "https://github.com/herobuxx/mi_driver/archive/refs/heads/main.zip"
            };
            return plan;
        }

        private string ResolveSystemExe(string exeName)
        {
            string winDir = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            if (!string.IsNullOrEmpty(winDir))
            {
                if (Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess)
                {
                    string sysnativePath = Path.Combine(winDir, @"Sysnative\" + exeName);
                    if (File.Exists(sysnativePath)) return sysnativePath;
                }
                string sys32Path = Path.Combine(winDir, @"System32\" + exeName);
                if (File.Exists(sys32Path)) return sys32Path;
            }
            return exeName;
        }

        private void DownloadFileAtomic(string url, string destPath, string referer)
        {
            string parentDir = Path.GetDirectoryName(destPath);
            if (!string.IsNullOrEmpty(parentDir) && !Directory.Exists(parentDir)) Directory.CreateDirectory(parentDir);
            string tmpPath = destPath + ".tmp";
            if (File.Exists(tmpPath)) { try { File.Delete(tmpPath); } catch { } }

            using (WebClient wc = new WebClient())
            {
                wc.Headers.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64)");
                if (!string.IsNullOrEmpty(referer)) wc.Headers.Add("Referer", referer);
                wc.DownloadFile(url, tmpPath);
            }

            FileInfo fi = new FileInfo(tmpPath);
            if (!fi.Exists || fi.Length <= 8192)
            {
                try { File.Delete(tmpPath); } catch { }
                throw new InvalidOperationException("Tep driver tai ve khong hop le (qua nho).");
            }
            byte[] head = new byte[Math.Min(64, (int)fi.Length)];
            using (FileStream fs = File.OpenRead(tmpPath))
            {
                fs.Read(head, 0, head.Length);
            }
            string headTxt = Encoding.ASCII.GetString(head).TrimStart().ToLowerInvariant();
            if (headTxt.StartsWith("<html") || headTxt.StartsWith("<!doc"))
            {
                try { File.Delete(tmpPath); } catch { }
                throw new InvalidOperationException("May chu tra ve trang HTML thay vi goi Driver.");
            }
            if (File.Exists(destPath)) { try { File.Delete(destPath); } catch { } }
            File.Move(tmpPath, destPath);
        }

        private string ResolveSamsungFallbackUrl()
        {
            string fallback = "https://developer.samsung.com/SDP/file/a2fcaf64-7aa3-49f7-b06f-9e646590d528";
            try
            {
                using (WebClient wc = new WebClient())
                {
                    wc.Headers.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64)");
                    string html = wc.DownloadString("https://developer.samsung.com/android-usb-driver");
                    System.Text.RegularExpressions.Match m = System.Text.RegularExpressions.Regex.Match(
                        html,
                        "/SDP/file/[0-9a-fA-F\\-]{36}",
                        System.Text.RegularExpressions.RegexOptions.IgnoreCase
                    );
                    if (m.Success) return "https://developer.samsung.com" + m.Value;
                }
            }
            catch { }
            return fallback;
        }

        private int RunHiddenProcess(string fileName, string arguments, int timeoutMs)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = fileName;
            psi.Arguments = arguments;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            using (Process p = Process.Start(psi))
            {
                if (p == null) throw new InvalidOperationException("Khong the khoi chay " + fileName);
                if (!p.WaitForExit(timeoutMs))
                {
                    try { p.Kill(); } catch { }
                    throw new TimeoutException(fileName + " chay qua thoi gian cho.");
                }
                return p.ExitCode;
            }
        }

        private int RunElevatedProcess(string fileName, string arguments, int timeoutMs)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = fileName;
            psi.Arguments = arguments;
            psi.UseShellExecute = true;
            psi.Verb = "runas";
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            using (Process p = Process.Start(psi))
            {
                if (p == null) throw new InvalidOperationException("Khong the khoi chay voi quyen Administrator: " + fileName);
                if (!p.WaitForExit(timeoutMs))
                {
                    try { p.Kill(); } catch { }
                    throw new TimeoutException(fileName + " cai dat qua thoi gian cho.");
                }
                return p.ExitCode;
            }
        }

        private bool IsBrandDriverInstalledNow(string detectKey)
        {
            Dictionary<string, object> drv = DetectDrivers(true);
            return drv.ContainsKey(detectKey) && drv[detectKey] is bool && (bool)drv[detectKey];
        }

        private void ExecuteDriverMethod(string kind, string[] urls, string silentArgs, string folderKey, string brandNorm, string label, string detectKey)
        {
            string brandDir = Path.Combine(Path.Combine(_sharedToolsDir, "drivers"), folderKey);
            if (!Directory.Exists(brandDir)) Directory.CreateDirectory(brandDir);

            string pnpPath = ResolveSystemExe("pnputil.exe");
            string expandPath = ResolveSystemExe("expand.exe");

            if (kind == "cab_pnputil")
            {
                string cabPath = Path.Combine(brandDir, "driver_pkg.cab");
                if (!File.Exists(cabPath) || new FileInfo(cabPath).Length <= 512000)
                {
                    lock (_drvSetupLock)
                    {
                        _drvSetupStatus = "downloading";
                        _drvSetupMsg = "Dang tai Driver " + label + " (WHQL)...";
                    }
                    DownloadFileAtomic(urls[0], cabPath, "");
                }

                lock (_drvSetupLock)
                {
                    _drvSetupStatus = "extracting";
                    _drvSetupMsg = "Dang giai nen goi Driver " + label + "...";
                }
                string exDir = Path.Combine(brandDir, "extracted");
                if (Directory.Exists(exDir)) { try { Directory.Delete(exDir, true); } catch { } }
                Directory.CreateDirectory(exDir);
                int expandCode = RunHiddenProcess(expandPath, "\"" + cabPath + "\" -F:* \"" + exDir + "\"", 45000);
                string[] infs = Directory.GetFiles(exDir, "*.inf", SearchOption.TopDirectoryOnly);
                if (infs.Length == 0)
                {
                    throw new InvalidOperationException("Khong tim thay file .inf sau khi giai nen .cab (ma " + expandCode + ").");
                }

                lock (_drvSetupLock)
                {
                    _drvSetupStatus = "installing";
                    _drvSetupMsg = "Dang cai Driver " + label + " vao Windows...";
                }
                int ec = RunElevatedProcess(pnpPath, "/add-driver \"" + exDir + "\\*.inf\" /install", 90000);
                if (ec != 0 && ec != 259 && ec != 3010 && !IsBrandDriverInstalledNow(detectKey))
                {
                    throw new InvalidOperationException("pnputil tra ve ma loi " + ec);
                }
                return;
            }

            if (kind == "zip_pnputil")
            {
                string exRoot = Path.Combine(brandDir, "extracted");
                if (Directory.Exists(exRoot)) { try { Directory.Delete(exRoot, true); } catch { } }
                Directory.CreateDirectory(exRoot);

                for (int i = 0; i < urls.Length; i++)
                {
                    string zp = Path.Combine(brandDir, "pkg_" + i + ".zip");
                    if (!File.Exists(zp) || new FileInfo(zp).Length <= 30720)
                    {
                        lock (_drvSetupLock)
                        {
                            _drvSetupStatus = "downloading";
                            _drvSetupMsg = urls.Length > 1
                                ? ("Dang tai Driver " + label + " (" + (i + 1) + "/" + urls.Length + ")...")
                                : ("Dang tai Driver " + label + "...");
                        }
                        DownloadFileAtomic(urls[i], zp, "");
                    }
                    lock (_drvSetupLock)
                    {
                        _drvSetupStatus = "extracting";
                        _drvSetupMsg = urls.Length > 1
                            ? ("Dang giai nen goi " + (i + 1) + "/" + urls.Length + "...")
                            : ("Dang giai nen Driver " + label + "...");
                    }
                    string subEx = Path.Combine(exRoot, "pkg_" + i);
                    Directory.CreateDirectory(subEx);
                    ZipFile.ExtractToDirectory(zp, subEx);
                }

                lock (_drvSetupLock)
                {
                    _drvSetupStatus = "installing";
                    _drvSetupMsg = "Dang cai Driver " + label + " vao Windows...";
                }

                int ec = 0;
                if (brandNorm == "honor")
                {
                    string archDir = "";
                    string archName = Environment.Is64BitOperatingSystem ? "X64" : "X86";
                    string[] goadbMatches = Directory.GetFiles(exRoot, "hw_goadb.inf", SearchOption.AllDirectories);
                    for (int i = 0; i < goadbMatches.Length; i++)
                    {
                        string dirPath = Path.GetDirectoryName(goadbMatches[i]);
                        if (!string.IsNullOrEmpty(dirPath) && dirPath.IndexOf(archName, StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            archDir = dirPath;
                            break;
                        }
                    }
                    if (string.IsNullOrEmpty(archDir) && goadbMatches.Length > 0)
                    {
                        archDir = Path.GetDirectoryName(goadbMatches[0]);
                    }
                    if (string.IsNullOrEmpty(archDir))
                    {
                        throw new InvalidOperationException("Khong tim thay thu muc Driver Honor/Huawei sau khi giai nen.");
                    }
                    ec = RunElevatedProcess(pnpPath, "/add-driver \"" + archDir + "\\*.inf\" /install", 90000);
                }
                else
                {
                    ec = RunElevatedProcess(pnpPath, "/add-driver \"" + exRoot + "\\*.inf\" /subdirs /install", 90000);
                }

                if (ec != 0 && ec != 259 && ec != 3010 && !IsBrandDriverInstalledNow(detectKey))
                {
                    throw new InvalidOperationException("pnputil tra ve ma loi " + ec);
                }
                return;
            }

            if (kind == "exe_silent")
            {
                string targetUrl = urls[0];
                string referer = "";
                string exeName = brandNorm + "_usb_driver.exe";
                if (brandNorm == "samsung")
                {
                    targetUrl = ResolveSamsungFallbackUrl();
                    referer = "https://developer.samsung.com/android-usb-driver";
                }
                string exePath = Path.Combine(brandDir, exeName);
                if (!File.Exists(exePath) || new FileInfo(exePath).Length <= 5 * 1024 * 1024)
                {
                    lock (_drvSetupLock)
                    {
                        _drvSetupStatus = "downloading";
                        _drvSetupMsg = "Dang tai bo cai Driver " + label + "...";
                    }
                    DownloadFileAtomic(targetUrl, exePath, referer);
                }

                lock (_drvSetupLock)
                {
                    _drvSetupStatus = "installing";
                    _drvSetupMsg = "Dang cai ngam Driver " + label + "...";
                }
                int ec = RunElevatedProcess(exePath, silentArgs, 120000);
                if (ec != 0 && ec != 3010 && !IsBrandDriverInstalledNow(detectKey))
                {
                    throw new InvalidOperationException("Trinh cai Driver tra ve ma loi " + ec);
                }
                return;
            }

            throw new InvalidOperationException("Phuong thuc cai Driver khong hop le: " + kind);
        }

        private Dictionary<string, object> StartInstallUsbDriver(string brand)
        {
            Dictionary<string, object> plan = GetDriverInstallPlan(brand);
            string brandNorm = Convert.ToString(plan["brand"]);
            string label = Convert.ToString(plan["label"]);
            string detectKey = Convert.ToString(plan["detectKey"]);
            string primaryKind = Convert.ToString(plan["kind"]);
            string[] primaryUrls = (string[])plan["urls"];
            string fallbackKind = Convert.ToString(plan["fallbackKind"]);
            string[] fallbackUrls = (string[])plan["fallbackUrls"];
            string silentArgs = Convert.ToString(plan["silentArgs"]);
            string folderKey = (brandNorm == "oppo" || brandNorm == "realme") ? "oplus" : brandNorm;

            lock (_drvSetupLock)
            {
                if (_drvSetupRunning)
                {
                    Dictionary<string, object> b = new Dictionary<string, object>();
                    b["ok"] = true;
                    b["status"] = _drvSetupStatus;
                    b["brand"] = _drvSetupBrand;
                    b["msg"] = _drvSetupMsg;
                    return b;
                }
                _drvSetupRunning = true;
                _drvSetupBrand = brandNorm;
                _drvSetupStatus = "downloading";
                _drvSetupMsg = "Dang tai Driver " + label + "...";
            }

            Task.Run(delegate()
            {
                try
                {
                    if (!Directory.Exists(_sharedToolsDir)) Directory.CreateDirectory(_sharedToolsDir);
                    try
                    {
                        ExecuteDriverMethod(primaryKind, primaryUrls, silentArgs, folderKey, brandNorm, label, detectKey);
                    }
                    catch (System.ComponentModel.Win32Exception w32)
                    {
                        if (w32.NativeErrorCode == 1223) throw;
                        if (!string.IsNullOrEmpty(fallbackKind) && fallbackUrls != null && fallbackUrls.Length > 0)
                        {
                            LogLine("[WARN] Goi Driver chinh cho " + label + " gap loi (" + w32.Message + "), dang tu chuyen sang nguon du phong...");
                            ExecuteDriverMethod(fallbackKind, fallbackUrls, silentArgs, folderKey, brandNorm, label, detectKey);
                        }
                        else
                        {
                            throw new InvalidOperationException(w32.Message, w32);
                        }
                    }
                    catch (Exception primaryEx)
                    {
                        if (!string.IsNullOrEmpty(fallbackKind) && fallbackUrls != null && fallbackUrls.Length > 0)
                        {
                            LogLine("[WARN] Goi Driver chinh cho " + label + " gap loi (" + primaryEx.Message + "), dang tu chuyen sang nguon du phong...");
                            ExecuteDriverMethod(fallbackKind, fallbackUrls, silentArgs, folderKey, brandNorm, label, detectKey);
                        }
                        else
                        {
                            throw;
                        }
                    }

                    bool okNow = IsBrandDriverInstalledNow(detectKey);
                    lock (_drvSetupLock)
                    {
                        _drvSetupStatus = "ready";
                        _drvSetupMsg = okNow
                            ? ("Da cai xong Driver " + label + "!")
                            : ("Da nap goi Driver " + label + " vao Windows.");
                    }
                    LogLine("[OK] Tu dong cai xong Driver " + label + " (detected=" + okNow + ").");
                }
                catch (System.ComponentModel.Win32Exception w32ex)
                {
                    if (w32ex.NativeErrorCode == 1223)
                    {
                        lock (_drvSetupLock)
                        {
                            _drvSetupStatus = "cancelled";
                            _drvSetupMsg = "Da huy cap quyen Administrator (UAC).";
                        }
                        LogLine("[WARN] Nguoi dung huy cap quyen Administrator khi cai USB Driver " + label + ".");
                    }
                    else
                    {
                        lock (_drvSetupLock)
                        {
                            _drvSetupStatus = "error:" + w32ex.Message;
                            _drvSetupMsg = w32ex.Message;
                        }
                        LogLine("[ERR] Install USB Driver (" + label + ") failed (Win32 " + w32ex.NativeErrorCode + "): " + w32ex.Message);
                    }
                }
                catch (Exception ex)
                {
                    lock (_drvSetupLock)
                    {
                        _drvSetupStatus = "error:" + ex.Message;
                        _drvSetupMsg = ex.Message;
                    }
                    LogLine("[ERR] Install USB Driver (" + label + ") failed: " + ex.Message);
                }
                finally
                {
                    lock (_drvSetupLock) { _drvSetupRunning = false; }
                }
            });

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["status"] = "downloading";
            res["brand"] = brandNorm;
            res["label"] = label;
            return res;
        }

        public static int CompareSemVer(string a, string b)
        {
            string[] pa = (a ?? "").Trim().Split('.');
            string[] pb = (b ?? "").Trim().Split('.');
            int len = Math.Max(3, Math.Max(pa.Length, pb.Length));
            for (int i = 0; i < len; i++)
            {
                int va = ParseSemVerSeg(i < pa.Length ? pa[i] : "0");
                int vb = ParseSemVerSeg(i < pb.Length ? pb[i] : "0");
                if (va > vb) return 1;
                if (va < vb) return -1;
            }
            return 0;
        }

        private static int ParseSemVerSeg(string seg)
        {
            if (string.IsNullOrEmpty(seg)) return 0;
            StringBuilder digits = new StringBuilder();
            for (int i = 0; i < seg.Length; i++)
            {
                if (char.IsDigit(seg[i])) digits.Append(seg[i]);
                else if (digits.Length > 0) break;
            }
            if (digits.Length == 0) return 0;
            int val;
            return int.TryParse(digits.ToString(), out val) ? val : 0;
        }

        private bool IsAnyJobBusy()
        {
            bool busy = false;
            lock (_flashLock) { if (_flash.running) busy = true; }
            if (busy) return true;
            lock (_dlLock) { if (_dl.running) busy = true; }
            if (busy) return true;
            lock (_miFlashLock) { if (_miFlash.running) busy = true; }
            if (busy) return true;
            lock (_miDlLock) { if (_miDl.running) busy = true; }
            if (busy) return true;
            lock (_oemFlashLock) { if (_oemFlash.running) busy = true; }
            if (busy) return true;
            lock (_oemDlLock) { if (_oemDl.running) busy = true; }
            if (busy) return true;
            lock (_setupLock) { if (_setupRunning) busy = true; }
            if (busy) return true;
            lock (_drvSetupLock) { if (_drvSetupRunning) busy = true; }
            if (busy) return true;
            if (IsBackupBusy()) return true;
            lock (_iosSetupLock) { if (_iosSetupRunning) busy = true; }
            return busy;
        }

        private static string ComputeSha256Hex(string filePath)
        {
            using (SHA256 sha = SHA256.Create())
            using (FileStream fs = File.OpenRead(filePath))
            {
                byte[] hash = sha.ComputeHash(fs);
                StringBuilder sb = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++)
                {
                    sb.Append(hash[i].ToString("x2"));
                }
                return sb.ToString();
            }
        }

        private void ShowTrayNotice(string title, string msg, ToolTipIcon icon)
        {
            try
            {
                if (_trayIcon != null) _trayIcon.ShowBalloonTip(3000, title, msg, icon);
            }
            catch { }
        }

        private Dictionary<string, object> StartSelfUpdate(bool force, bool notifyTray)
        {
            lock (_selfUpdLock)
            {
                if (_selfUpdRunning)
                {
                    Dictionary<string, object> busyRes = new Dictionary<string, object>();
                    busyRes["ok"] = true;
                    busyRes["status"] = _selfUpdStatus;
                    busyRes["msg"] = _selfUpdMsg;
                    busyRes["target"] = _selfUpdTarget;
                    return busyRes;
                }
                if (!File.Exists(Path.Combine(_baseDir, "TT-Mobile-Bridge.ps1")))
                {
                    Dictionary<string, object> unsup = new Dictionary<string, object>();
                    unsup["ok"] = false;
                    unsup["status"] = "unsupported";
                    unsup["error"] = "Khong tim thay TT-Mobile-Bridge.ps1 trong thu muc hien tai.";
                    return unsup;
                }
                if (IsAnyJobBusy())
                {
                    Dictionary<string, object> jobBusy = new Dictionary<string, object>();
                    jobBusy["ok"] = false;
                    jobBusy["status"] = "busy";
                    jobBusy["error"] = "Bridge PC dang chay tac vu khac — vui long cho hoan tat.";
                    return jobBusy;
                }
                _selfUpdRunning = true;
                _selfUpdStatus = "checking";
                _selfUpdTarget = "";
                _selfUpdMsg = "Dang kiem tra phien ban Bridge PC moi...";
            }

            Task.Run(delegate()
            {
                try
                {
                    string manifestJson;
                    using (WebClient wc = new WebClient())
                    {
                        wc.Encoding = Encoding.UTF8;
                        wc.Headers.Add("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64)");
                        manifestJson = wc.DownloadString(BRIDGE_MANIFEST_URL + "?t=" + DateTime.UtcNow.Ticks);
                    }
                    Dictionary<string, object> man = _json.Deserialize<Dictionary<string, object>>(manifestJson);
                    string remoteVer = GetStr(man, "version").Trim();
                    string zipUrl = GetStr(man, "zipUrl").Trim();
                    string zipSha256 = GetStr(man, "zipSha256").Trim().ToLowerInvariant();
                    long minSize = 100000;
                    if (man != null && man.ContainsKey("minSize") && man["minSize"] != null)
                    {
                        try { minSize = Convert.ToInt64(man["minSize"]); } catch { }
                    }
                    if (string.IsNullOrEmpty(remoteVer) || string.IsNullOrEmpty(zipUrl))
                    {
                        throw new InvalidOperationException("Manifest cap nhat khong hop le.");
                    }

                    if (CompareSemVer(remoteVer, BRIDGE_VERSION) <= 0 && !force)
                    {
                        lock (_selfUpdLock)
                        {
                            _selfUpdStatus = "uptodate";
                            _selfUpdTarget = BRIDGE_VERSION;
                            _selfUpdMsg = "Da la ban moi nhat v" + BRIDGE_VERSION;
                        }
                        if (notifyTray) ShowTrayNotice("T&T Mobile Bridge PC", "Da la ban moi nhat v" + BRIDGE_VERSION + ".", ToolTipIcon.Info);
                        return;
                    }

                    lock (_selfUpdLock)
                    {
                        _selfUpdStatus = "downloading";
                        _selfUpdTarget = remoteVer;
                        _selfUpdMsg = "Dang tai Bridge PC v" + remoteVer + "...";
                    }
                    if (notifyTray) ShowTrayNotice("T&T Mobile Bridge PC", "Dang tu dong cap nhat len v" + remoteVer + "...", ToolTipIcon.Info);

                    string updDir = Path.Combine(_workDir, "self_update");
                    if (!Directory.Exists(updDir)) Directory.CreateDirectory(updDir);
                    string zipPath = Path.Combine(updDir, "TT-Mobile-Bridge-Win.zip");
                    DownloadFileAtomic(zipUrl + "?t=" + DateTime.UtcNow.Ticks, zipPath, "");

                    FileInfo zfi = new FileInfo(zipPath);
                    if (!zfi.Exists || zfi.Length < minSize)
                    {
                        throw new InvalidOperationException("Goi cap nhat tai ve qua nho (" + (zfi.Exists ? zfi.Length : 0) + " bytes).");
                    }
                    if (!string.IsNullOrEmpty(zipSha256))
                    {
                        string actualHash = ComputeSha256Hex(zipPath);
                        if (!string.Equals(actualHash, zipSha256, StringComparison.OrdinalIgnoreCase))
                        {
                            throw new InvalidOperationException("Sai ma kiem tra SHA-256 goi cap nhat.");
                        }
                    }

                    string stagedDir = Path.Combine(updDir, "staged");
                    if (Directory.Exists(stagedDir)) { try { Directory.Delete(stagedDir, true); } catch { } }
                    Directory.CreateDirectory(stagedDir);
                    ZipFile.ExtractToDirectory(zipPath, stagedDir);

                    string[] ps1Matches = Directory.GetFiles(stagedDir, "TT-Mobile-Bridge.ps1", SearchOption.AllDirectories);
                    if (ps1Matches.Length == 0)
                    {
                        throw new InvalidOperationException("Khong tim thay TT-Mobile-Bridge.ps1 trong goi cap nhat.");
                    }
                    string newPs1Path = ps1Matches[0];
                    string sourceRoot = Path.GetDirectoryName(newPs1Path);
                    FileInfo ps1Info = new FileInfo(newPs1Path);
                    string ps1Sample = File.ReadAllText(newPs1Path, Encoding.UTF8);
                    if (ps1Info.Length <= 100000 || ps1Sample.IndexOf("namespace TTMobileBridge", StringComparison.Ordinal) < 0 || ps1Sample.IndexOf("Add-Type", StringComparison.Ordinal) < 0)
                    {
                        throw new InvalidOperationException("File TT-Mobile-Bridge.ps1 moi khong hop le.");
                    }

                    lock (_selfUpdLock)
                    {
                        _selfUpdStatus = "restarting";
                        _selfUpdMsg = "Dang ap dung ban v" + remoteVer + " va khoi dong lai ngam...";
                    }

                    string curPs1 = Path.Combine(_baseDir, "TT-Mobile-Bridge.ps1");
                    string bakPs1 = Path.Combine(_baseDir, "TT-Mobile-Bridge.ps1.bak");
                    try { if (File.Exists(curPs1)) File.Copy(curPs1, bakPs1, true); } catch { }

                    string[] copyNames = new[] { "TT-Mobile-Bridge.ps1", "Chay-TT-Bridge.bat", "Run-Silent.vbs", "HUONG-DAN.txt", "auth_param.dat" };
                    for (int i = 0; i < copyNames.Length; i++)
                    {
                        string srcFile = Path.Combine(sourceRoot, copyNames[i]);
                        string dstFile = Path.Combine(_baseDir, copyNames[i]);
                        if (File.Exists(srcFile))
                        {
                            File.Copy(srcFile, dstFile, true);
                        }
                    }

                    LogLine("[OK] Da tai & giai nen Bridge PC v" + remoteVer + " (SHA-256 OK). Dang khoi dong lai ngam...");
                    Thread.Sleep(350);
                    Stop();
                    Thread.Sleep(250);

                    string vbsPath = Path.Combine(_baseDir, "Run-Silent.vbs");
                    ProcessStartInfo launchPsi = new ProcessStartInfo();
                    if (File.Exists(vbsPath))
                    {
                        launchPsi.FileName = ResolveSystemExe("wscript.exe");
                        launchPsi.Arguments = "//nologo \"" + vbsPath + "\"";
                    }
                    else
                    {
                        launchPsi.FileName = "powershell.exe";
                        launchPsi.Arguments = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + curPs1 + "\"";
                    }
                    launchPsi.WorkingDirectory = _baseDir;
                    launchPsi.UseShellExecute = false;
                    launchPsi.CreateNoWindow = true;
                    Process.Start(launchPsi);

                    Thread.Sleep(150);
                    try { Application.Exit(); } catch { }
                    Environment.Exit(0);
                }
                catch (Exception ex)
                {
                    lock (_selfUpdLock)
                    {
                        _selfUpdStatus = "error:" + ex.Message;
                        _selfUpdMsg = ex.Message;
                    }
                    LogLine("[WARN] Self-update check failed: " + ex.Message);
                    if (notifyTray) ShowTrayNotice("T&T Mobile Bridge PC", "Khong the kiem tra cap nhat: " + ex.Message, ToolTipIcon.Warning);
                }
                finally
                {
                    lock (_selfUpdLock) { _selfUpdRunning = false; }
                }
            });

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["status"] = "checking";
            return res;
        }

        private byte[] LoadAuthParamBytes()
        {
            string[] locs = new[] {
                Path.Combine(_baseDir, "auth_param.dat"),
                Path.Combine(_sharedToolsDir, "auth_param.dat"),
                Path.Combine(_toolsDir, "auth_param.dat")
            };
            for (int i = 0; i < locs.Length; i++)
            {
                try
                {
                    if (File.Exists(locs[i]) && new FileInfo(locs[i]).Length > 100000)
                    {
                        return File.ReadAllBytes(locs[i]);
                    }
                }
                catch { }
            }
            string dlDest = Path.Combine(_sharedToolsDir, "auth_param.dat");
            try { Directory.CreateDirectory(_sharedToolsDir); } catch { }
            using (WebClient wc = new WebClient())
            {
                wc.DownloadFile("https://dangquoctai92-cloud.github.io/tt-mobile/bridge/auth_param.dat", dlDest);
            }
            return File.ReadAllBytes(dlDest);
        }

        private string XmlText(XmlDocument doc, string xpath)
        {
            if (doc == null) return "";
            XmlNode n = doc.SelectSingleNode(xpath);
            return n != null ? (n.InnerText ?? "").Trim() : "";
        }

        private Dictionary<string, object> StartDirectFusDownload(string model, string csc, string build, string savePath, string saveDir, string fallbackUrl)
        {
            string chosenDir = !string.IsNullOrEmpty(saveDir) ? saveDir : (!string.IsNullOrEmpty(_customSaveDir) ? _customSaveDir : (Directory.Exists(_downloadsDir) ? _downloadsDir : _fwDir));
            try { if (!Directory.Exists(chosenDir)) Directory.CreateDirectory(chosenDir); } catch { }

            string defaultFile = string.Format("{0}_{1}_{2}.zip", model, csc, string.IsNullOrEmpty(build) ? "STOCK" : build);
            char[] badChars = Path.GetInvalidFileNameChars();
            for (int i = 0; i < badChars.Length; i++) defaultFile = defaultFile.Replace(badChars[i], '_');

            string finalTarget = !string.IsNullOrEmpty(savePath) ? savePath : Path.Combine(chosenDir, defaultFile);
            if (!finalTarget.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)) finalTarget += ".zip";
            try
            {
                string parent = Path.GetDirectoryName(finalTarget);
                if (!string.IsNullOrEmpty(parent) && !Directory.Exists(parent)) Directory.CreateDirectory(parent);
            }
            catch { }

            lock (_dlLock)
            {
                if (_dl.running)
                {
                    Dictionary<string, object> busy = new Dictionary<string, object>();
                    busy["ok"] = false;
                    busy["error"] = "Dang co tien trinh tai Firmware dang chay.";
                    return busy;
                }
                _dl = new DownloadJobState();
                _dl.running = true;
                _dl.stage = "1/3: \u0110ang l\u1ea5y th\u00f4ng tin FOTA t\u1eeb m\u00e1y ch\u1ee7 Samsung...";
                _dl.fileName = Path.GetFileName(finalTarget);
                _dl.targetPath = finalTarget;
                _dl.fallbackUrl = fallbackUrl;
                _dl.updatedAtMs = NowUnixMs();
            }

            Task.Run(delegate { ExecuteDirectFusDownload(model, csc, build, finalTarget, fallbackUrl); });

            Dictionary<string, object> ok = new Dictionary<string, object>();
            ok["ok"] = true;
            ok["mode"] = "direct_fus";
            ok["started"] = true;
            ok["targetPath"] = finalTarget;
            ok["fallbackUrl"] = fallbackUrl;
            return ok;
        }

        private void ExecuteDirectFusDownload(string model, string csc, string buildHint, string targetPath, string fallbackUrl)
        {
            string partPath = targetPath + ".part";
            try
            {
                byte[] authData = LoadAuthParamBytes();

                // 1. Fetch official Samsung FOTA XML for exact 4-part version string
                string fwVer = "";
                try
                {
                    string fotaUrl = string.Format("https://fota-cloud-dn.ospserver.net/firmware/{0}/{1}/version.xml", csc, model);
                    HttpWebRequest fReq = (HttpWebRequest)WebRequest.Create(fotaUrl);
                    fReq.Method = "GET";
                    fReq.UserAgent = "Kies2.0_FUS";
                    fReq.Timeout = 10000;
                    using (HttpWebResponse fResp = (HttpWebResponse)fReq.GetResponse())
                    using (StreamReader sr = new StreamReader(fResp.GetResponseStream(), Encoding.UTF8))
                    {
                        XmlDocument fDoc = new XmlDocument();
                        fDoc.LoadXml(sr.ReadToEnd());
                        string rawVer = XmlText(fDoc, "//firmware/version/latest");
                        if (!string.IsNullOrEmpty(rawVer))
                        {
                            string[] sp = rawVer.Split('/');
                            fwVer = sp.Length == 3 ? (sp[0] + "/" + sp[1] + "/" + sp[2] + "/" + sp[0]) : rawVer;
                        }
                    }
                }
                catch { }

                if (string.IsNullOrEmpty(fwVer) && !string.IsNullOrEmpty(buildHint))
                {
                    fwVer = buildHint + "/" + buildHint + "/" + buildHint + "/" + buildHint;
                }
                if (string.IsNullOrEmpty(fwVer))
                {
                    FailDirectDownload("Khong lay duoc ma phien ban FOTA cho " + model + "/" + csc + ". Bam thu lai hoac chon file ROM co san tren PC!");
                    return;
                }

                string nonce = "";
                string auth = "";
                string sessionId = "";

                Func<string, string, string> postSmart = delegate(string ep, string xmlBody)
                {
                    HttpWebRequest req = (HttpWebRequest)WebRequest.Create("https://neofussvr.sslcs.cdngc.net/" + ep);
                    req.Method = "POST";
                    req.UserAgent = "SMART 2.0";
                    req.Timeout = 15000;
                    req.Headers["Authorization"] = "FUS nonce=\"" + nonce + "\", signature=\"" + auth + "\", nc=\"\", type=\"\", realm=\"\"";
                    if (!string.IsNullOrEmpty(sessionId))
                    {
                        req.Headers["Cookie"] = "JSESSIONID=" + sessionId + ";SESSION=" + sessionId;
                    }
                    byte[] b = Encoding.UTF8.GetBytes(xmlBody ?? "");
                    req.ContentLength = b.Length;
                    if (b.Length > 0)
                    {
                        using (Stream st = req.GetRequestStream()) st.Write(b, 0, b.Length);
                    }
                    using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                    {
                        string nHdr = resp.Headers["NONCE"];
                        if (!string.IsNullOrEmpty(nHdr))
                        {
                            nonce = nHdr;
                            auth = SamsungFusCrypto.AuthenticateNonce(authData, nonce);
                        }
                        string sc = resp.Headers["Set-Cookie"];
                        if (!string.IsNullOrEmpty(sc))
                        {
                            string[] scParts = sc.Split(';', ',');
                            for (int i = 0; i < scParts.Length; i++)
                            {
                                string tr = scParts[i].Trim();
                                if (tr.StartsWith("JSESSIONID=")) sessionId = tr.Substring(11);
                                else if (tr.StartsWith("SESSION=")) sessionId = tr.Substring(8);
                            }
                        }
                        using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                        {
                            return sr.ReadToEnd();
                        }
                    }
                };

                // 2. Smart FUS Handshake + BinaryInform + BinaryInit
                lock (_dlLock)
                {
                    _dl.stage = "2/3: \u0110ang x\u00e1c th\u1ef1c m\u00e1y ch\u1ee7 Samsung FUS...";
                    _dl.updatedAtMs = NowUnixMs();
                }
                postSmart("NF_SmartDownloadGenerateNonce.do", "");
                if (_dl.aborted) { AbortDirectCleanup(partPath); return; }

                string informXml =
                    "<FUSMsg><FUSHdr><ProtoVer>1</ProtoVer><SessionID>0</SessionID><MsgID>1</MsgID></FUSHdr><FUSBody><Put>" +
                    "<CmdID>1</CmdID>" +
                    "<REQUEST_TYPE><Data>2</Data></REQUEST_TYPE>" +
                    "<BINARY_SW_VERSION><Data>" + SecurityElementEscape(fwVer) + "</Data></BINARY_SW_VERSION>" +
                    "<DEVICE_SN_NUMBER><Data></Data></DEVICE_SN_NUMBER>" +
                    "<BINARY_LOCAL_CODE><Data>" + SecurityElementEscape(csc) + "</Data></BINARY_LOCAL_CODE>" +
                    "<BINARY_MODEL_NAME><Data>" + SecurityElementEscape(model) + "</Data></BINARY_MODEL_NAME>" +
                    "<ACCESS_MODE><Data>1</Data></ACCESS_MODE>" +
                    "<BINARY_NATURE><Data>1</Data></BINARY_NATURE>" +
                    "<LOGIC_CHECK><Data>" + SecurityElementEscape(SamsungFusCrypto.GetLogicCheck(fwVer, nonce)) + "</Data></LOGIC_CHECK>" +
                    "</Put></FUSBody></FUSMsg>";

                string infResp = postSmart("NF_SmartDownloadBinaryInform.do", informXml);
                XmlDocument infDoc = new XmlDocument();
                infDoc.LoadXml(infResp);
                string status = XmlText(infDoc, "//FUSBody/Results/Status");
                string encName = XmlText(infDoc, "//FUSBody/Put/BINARY_NAME/Data");
                string mpath = XmlText(infDoc, "//FUSBody/Put/MODEL_PATH/Data");
                string sizeStr = XmlText(infDoc, "//FUSBody/Put/BINARY_BYTE_SIZE/Data");
                string mtype = XmlText(infDoc, "//FUSBody/Put/DEVICE_MODEL_TYPE/Data");
                string logicFac = XmlText(infDoc, "//FUSBody/Put/LOGIC_VALUE_FACTORY/Data");
                if (string.IsNullOrEmpty(logicFac)) logicFac = XmlText(infDoc, "//FUSBody/Put/LOGIC_VALUE_HOME/Data");
                string latestSw = XmlText(infDoc, "//FUSBody/Results/BINARY_SW_VERSION/Data");
                if (string.IsNullOrEmpty(latestSw)) latestSw = fwVer;

                long totalBytes;
                long.TryParse(sizeStr, out totalBytes);
                if (string.IsNullOrEmpty(encName) || totalBytes <= 0 || (status != "S00" && status != "200"))
                {
                    FailDirectDownload("May chu Samsung FUS tra ma " + (string.IsNullOrEmpty(status) ? "khong ro" : status) + ". Bam thu lai hoac chon file ROM co san tren PC!");
                    return;
                }

                string special = encName.Length >= 25 ? encName.Substring(encName.Length - 25, 16) : encName.Split('.')[0];
                string initXml =
                    "<FUSMsg><FUSHdr><ProtoVer>1</ProtoVer><SessionID>0</SessionID><MsgID>1</MsgID></FUSHdr><FUSBody><Put>" +
                    "<BINARY_NAME><Data>" + SecurityElementEscape(encName) + "</Data></BINARY_NAME>" +
                    "<BINARY_SW_VERSION><Data>" + SecurityElementEscape(latestSw) + "</Data></BINARY_SW_VERSION>" +
                    "<DEVICE_LOCAL_CODE><Data>" + SecurityElementEscape(csc) + "</Data></DEVICE_LOCAL_CODE>" +
                    (string.IsNullOrEmpty(mtype) ? "" : ("<DEVICE_MODEL_TYPE><Data>" + SecurityElementEscape(mtype) + "</Data></DEVICE_MODEL_TYPE>")) +
                    "<LOGIC_CHECK><Data>" + SecurityElementEscape(SamsungFusCrypto.GetLogicCheck(special, nonce)) + "</Data></LOGIC_CHECK>" +
                    "</Put></FUSBody></FUSMsg>";
                postSmart("NF_SmartDownloadBinaryInitForMass.do", initXml);
                if (_dl.aborted) { AbortDirectCleanup(partPath); return; }

                byte[] aesKey = SamsungFusCrypto.ComputeDecryptionKey(encName, model, csc, latestSw, logicFac);
                string dlUrl = "http://cloud-neofussvr.samsungmobile.com/NF_SmartDownloadBinaryForMass.do?file=" + mpath + encName;

                lock (_dlLock)
                {
                    _dl.totalBytes = totalBytes;
                    _dl.stage = "3/3: \u0110ang t\u1ea3i & gi\u1ea3i m\u00e3 tr\u1ef1c ti\u1ebfp t\u1eeb m\u00e1y ch\u1ee7 Samsung...";
                    _dl.updatedAtMs = NowUnixMs();
                }
                LogLine(string.Format("[FUS] Bat dau tai {0} ({1:0.##} GB) -> {2}", Path.GetFileName(targetPath), (double)totalBytes / (1024.0 * 1024.0 * 1024.0), targetPath));

                // 3. Stream download + on-the-fly AES-128-ECB decryption with up to 5 Range retries
                long encryptedCursor = 0;
                Stopwatch sw = Stopwatch.StartNew();
                DateTime dlWinStart = DateTime.UtcNow;
                long dlWinBase = 0;
                double dlLastMbps = 0;
                DateTime lastTick = DateTime.MinValue;
                bool completed = false;

                using (FileStream plainOut = new FileStream(partPath, FileMode.Create, FileAccess.Write, FileShare.Read, 1048576))
                {
                    for (int attempt = 0; attempt < 6 && !completed; attempt++)
                    {
                        if (_dl.aborted) { break; }
                        long resumeOff = (encryptedCursor / 16L) * 16L;
                        if (resumeOff != plainOut.Position)
                        {
                            plainOut.Seek(resumeOff, SeekOrigin.Begin);
                            plainOut.SetLength(resumeOff);
                        }

                        HttpWebRequest dreq = (HttpWebRequest)WebRequest.Create(dlUrl);
                        dreq.Method = "GET";
                        dreq.UserAgent = "SMART 2.0";
                        dreq.Timeout = 20000;
                        dreq.ReadWriteTimeout = 30000;
                        dreq.Headers["Authorization"] = "FUS nonce=\"" + nonce + "\", signature=\"" + auth + "\", nc=\"\", type=\"\", realm=\"\"";
                        if (resumeOff > 0) dreq.AddRange(resumeOff);

                        lock (_dlLock) { _dl.activeReq = dreq; }
                        try
                        {
                            using (HttpWebResponse dresp = (HttpWebResponse)dreq.GetResponse())
                            using (Stream encStream = dresp.GetResponseStream())
                            {
                                completed = FusStreamDecryptor.DecryptStream(
                                    encStream,
                                    plainOut,
                                    aesKey,
                                    totalBytes,
                                    resumeOff,
                                    delegate { return _dl.aborted; },
                                    delegate(long doneBytes)
                                    {
                                        encryptedCursor = doneBytes;
                                        DateTime now = DateTime.UtcNow;
                                        double winSec = (now - dlWinStart).TotalSeconds;
                                        if (winSec >= 1.0)
                                        {
                                            dlLastMbps = ((double)(doneBytes - dlWinBase) / 1048576.0) / winSec;
                                            dlWinStart = now;
                                            dlWinBase = doneBytes;
                                        }
                                        if ((now - lastTick).TotalMilliseconds < 200 && doneBytes < totalBytes) return;
                                        lastTick = now;
                                        double sec = Math.Max(0.2, sw.Elapsed.TotalSeconds);
                                        double instMbps = dlLastMbps > 0 ? dlLastMbps : (((double)doneBytes / 1048576.0) / sec);
                                        double pctExact = totalBytes > 0 ? Math.Min(99.9, (100.0 * (double)doneBytes) / (double)totalBytes) : 0.0;
                                        int pct = (int)Math.Round(pctExact);
                                        if (pct > 99 && doneBytes < totalBytes) pct = 99;
                                        lock (_dlLock)
                                        {
                                            _dl.downloadedBytes = doneBytes;
                                            _dl.pctExact = Math.Round(pctExact, 1);
                                            _dl.pct = pct;
                                            _dl.speed = string.Format(CultureInfo.InvariantCulture, "{0:0.#} MB/s", instMbps);
                                            _dl.updatedAtMs = NowUnixMs();
                                        }
                                    }
                                );
                            }
                        }
                        catch (Exception ex)
                        {
                            if (_dl.aborted || attempt >= 5) throw;
                            LogLine("[WARN] Tam ngat ket noi FUS (" + ex.Message + "), dang tu noi lai o " + resumeOff + "...");
                            Thread.Sleep(1200);
                        }
                        finally
                        {
                            lock (_dlLock) { _dl.activeReq = null; }
                        }
                    }
                    plainOut.Flush();
                }

                if (_dl.aborted || !completed)
                {
                    AbortDirectCleanup(partPath);
                    return;
                }

                if (File.Exists(targetPath)) File.Delete(targetPath);
                File.Move(partPath, targetPath);

                long finalDiskSize = new FileInfo(targetPath).Length;
                lock (_dlLock)
                {
                    _dl.running = false;
                    _dl.done = true;
                    _dl.ok = true;
                    _dl.pct = 100;
                    _dl.pctExact = 100.0;
                    _dl.downloadedBytes = finalDiskSize;
                    _dl.totalBytes = finalDiskSize;
                    _dl.speed = "0 MB/s";
                    _dl.stage = "Hoan tat tai & giai ma Firmware!";
                    _dl.updatedAtMs = NowUnixMs();
                }
                LogLine("[OK] Tai & giai ma xong Firmware: " + targetPath);
            }
            catch (Exception ex)
            {
                try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                if (_dl.aborted)
                {
                    AbortDirectCleanup(partPath);
                }
                else
                {
                    FailDirectDownload("Loi tai FUS: " + ex.Message);
                }
            }
        }

        private string SecurityElementEscape(string s)
        {
            if (string.IsNullOrEmpty(s)) return "";
            return s.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;").Replace("\"", "&quot;").Replace("'", "&apos;");
        }

        private void FailDirectDownload(string err)
        {
            lock (_dlLock)
            {
                _dl.running = false;
                _dl.done = true;
                _dl.ok = false;
                _dl.error = err;
                _dl.stage = err;
                _dl.speed = "0 MB/s";
            }
            LogLine("[ERR] Direct FUS download: " + err);
        }

        private void AbortDirectCleanup(string partPath)
        {
            try { if (!string.IsNullOrEmpty(partPath) && File.Exists(partPath)) File.Delete(partPath); } catch { }
            lock (_dlLock)
            {
                _dl.running = false;
                _dl.done = true;
                _dl.ok = false;
                _dl.aborted = true;
                _dl.stage = "Da huy tai Firmware";
                _dl.speed = "0 MB/s";
            }
        }

        private Dictionary<string, object> GetDownloadStatus()
        {
            lock (_dlLock)
            {
                Dictionary<string, object> d = new Dictionary<string, object>();
                d["running"] = _dl.running;
                d["done"] = _dl.done;
                d["ok"] = _dl.ok;
                d["aborted"] = _dl.aborted;
                d["error"] = _dl.error;
                d["stage"] = _dl.stage;
                d["pct"] = _dl.pct;
                d["pctExact"] = _dl.pctExact;
                d["downloadedBytes"] = _dl.downloadedBytes;
                d["totalBytes"] = _dl.totalBytes;
                d["speed"] = _dl.speed;
                d["fileName"] = _dl.fileName;
                d["targetPath"] = _dl.targetPath;
                d["fallbackUrl"] = _dl.fallbackUrl;
                d["updatedAtMs"] = _dl.updatedAtMs;
                return d;
            }
        }

        private Dictionary<string, object> AbortDirectDownload()
        {
            string partPath = "";
            lock (_dlLock)
            {
                _dl.aborted = true;
                if (!string.IsNullOrEmpty(_dl.targetPath)) partPath = _dl.targetPath + ".part";
                if (_dl.activeReq != null)
                {
                    try { _dl.activeReq.Abort(); } catch { }
                }
            }
            Task.Run(delegate {
                Thread.Sleep(250);
                try { if (!string.IsNullOrEmpty(partPath) && File.Exists(partPath)) File.Delete(partPath); } catch { }
            });
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        // ==================== XIAOMI ENGINE & ENDPOINTS (v2.3.1) ====================

        public static void ResolveXiaomiStrategy(string connType, bool? blUnlocked, out string flashStrategy, out string recommendedMethod, out string reason)
        {
            string ct = (connType ?? "").Trim().ToLowerInvariant();
            if (ct == "edl9008" || ct == "mtk_brom")
            {
                flashStrategy = "edl_blocked";
                recommendedMethod = "None";
                reason = "Thiet bi dang o cong 9008/BROM — can Xiaomi Auth Server.";
                return;
            }
            if (ct == "sideload")
            {
                flashStrategy = "sideload";
                recommendedMethod = "Recovery";
                reason = "Dang o Mi Assistant Recovery — tu chon nap Recovery ROM (.zip) qua miotaV3.";
                return;
            }
            if (blUnlocked.HasValue && !blUnlocked.Value)
            {
                flashStrategy = "sideload";
                recommendedMethod = "Recovery";
                reason = "Bootloader dang KHOA — tu dong chuyen sang nap Recovery ROM (.zip) qua Mi Assistant.";
                return;
            }
            if (blUnlocked.HasValue && blUnlocked.Value)
            {
                flashStrategy = "fastboot";
                recommendedMethod = "Fastboot";
                reason = "Bootloader da UNLOCK — tu dong chon nap Fastboot ROM (.tgz).";
                return;
            }
            flashStrategy = "sideload";
            recommendedMethod = "Recovery";
            reason = "Chua xac dinh trang thai Unlock BL — mac dinh an toan theo Mi Assistant (.zip).";
        }

        private void ApplyXiaomiStrategyFields(Dictionary<string, object> res, string connType, bool? blUnlocked)
        {
            string fs, rm, rs;
            ResolveXiaomiStrategy(connType, blUnlocked, out fs, out rm, out rs);
            res["flashStrategy"] = fs;
            res["recommendedMethod"] = rm;
            res["strategyReason"] = rs;
        }

        private string InferXiaomiRegionFromString(string raw)
        {
            string s = (raw ?? "").Trim().ToUpperInvariant();
            if (string.IsNullOrEmpty(s)) return "";
            if (s.Contains("EUXM") || s.Contains("EEA") || s == "EU" || s == "EEA") return "EU";
            if (s.Contains("IDXM") || s == "ID") return "ID";
            if (s.Contains("TWXM") || s == "TW") return "TW";
            if (s.Contains("INXM") || s == "IN" || s == "INDIA") return "IN";
            if (s.Contains("RUXM") || s == "RU") return "RU";
            if (s.Contains("TRXM") || s == "TR") return "TR";
            if (s.Contains("JPXM") || s == "JP") return "JP";
            if (s.Contains("KRXM") || s == "KR") return "KR";
            if (s.Contains("CNXM") || s == "CN" || s == "CHINA") return "CN";
            if (s.Contains("MIXM") || s == "MI" || s == "GLOBAL" || s == "GL") return "MI";
            return "";
        }

        private Dictionary<string, object> DetectXiaomi()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["connected"] = false;
            res["connType"] = "";
            res["inFastboot"] = false;
            res["inSideload"] = false;
            res["adbReady"] = false;

            ToolPaths tp = LocateTools();

            // 1. Check Fastboot
            if (!string.IsNullOrEmpty(tp.fastbootPath))
            {
                string fbDev = RunCmdCombined(tp.fastbootPath, "devices", 2500);
                Match fm = Regex.Match(fbDev ?? "", @"^(\S+)\s+fastboot\b", RegexOptions.IgnoreCase | RegexOptions.Multiline);
                if (fm.Success)
                {
                    string fbSerial = fm.Groups[1].Value.Trim();
                    string infoTxt = RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar product", 2500) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar unlocked", 2500) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar anti", 2500) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar current-slot", 2000) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar hw_country", 2000) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem device-info", 2000);

                    string prod = "";
                    Match mp = Regex.Match(infoTxt, @"product:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (mp.Success) prod = mp.Groups[1].Value.Trim().ToLowerInvariant();

                    string pnpFb = GetConnectedUsbDeviceIds();
                    string fbBrand = IdentifyBrandFromUsbVid(pnpFb, prod);
                    if (!string.IsNullOrEmpty(fbBrand) && fbBrand != "xiaomi")
                    {
                        res["brandMismatch"] = true;
                        res["detectedBrand"] = fbBrand.ToUpperInvariant();
                        res["mismatchMsg"] = string.Format("Dang cam may {0} ({1}) qua Fastboot — tu dong chuyen sang dung hang!", fbBrand.ToUpperInvariant(), string.IsNullOrEmpty(prod) ? fbBrand : prod);
                        return res;
                    }

                    bool? blUnlocked = null;
                    Match mu = Regex.Match(infoTxt, @"unlocked:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (mu.Success)
                    {
                        string uv = mu.Groups[1].Value.Trim().ToLowerInvariant();
                        if (uv == "yes" || uv == "true" || uv == "1") blUnlocked = true;
                        else if (uv == "no" || uv == "false" || uv == "0") blUnlocked = false;
                    }
                    else if (Regex.IsMatch(infoTxt, @"Device unlocked:\s*true", RegexOptions.IgnoreCase))
                    {
                        blUnlocked = true;
                    }
                    else if (Regex.IsMatch(infoTxt, @"Device unlocked:\s*false", RegexOptions.IgnoreCase))
                    {
                        blUnlocked = false;
                    }

                    int antiVal = -1;
                    Match ma = Regex.Match(infoTxt, @"anti:\s*(\d+)", RegexOptions.IgnoreCase);
                    if (ma.Success) int.TryParse(ma.Groups[1].Value, out antiVal);

                    string slot = "";
                    Match ms = Regex.Match(infoTxt, @"current-slot:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (ms.Success) slot = ms.Groups[1].Value.Trim();

                    string hwCountry = "";
                    Match mc = Regex.Match(infoTxt, @"hw_country:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (mc.Success) hwCountry = mc.Groups[1].Value.Trim();

                    string rgn = InferXiaomiRegionFromString(hwCountry);
                    string cName = !string.IsNullOrEmpty(prod) ? _miCatalog.LookupCommercialName(prod) : "";

                    res["connected"] = true;
                    res["connType"] = "fastboot";
                    res["inFastboot"] = true;
                    res["serial"] = fbSerial;
                    res["codename"] = prod;
                    res["commercialName"] = string.IsNullOrEmpty(cName) ? ("Xiaomi " + prod) : cName;
                    res["bootloaderUnlocked"] = blUnlocked;
                    res["anti"] = antiVal;
                    res["slot"] = slot;
                    res["regionHint"] = string.IsNullOrEmpty(rgn) ? "MI" : rgn;
                    res["port"] = "Fastboot (" + fbSerial + ")";
                    res["mode"] = "Fastboot USB";
                    ApplyXiaomiStrategyFields(res, "fastboot", blUnlocked);
                    return res;
                }
            }

            // 2 & 3. Check ADB (Sideload Mi Assistant or normal Android ADB)
            if (!string.IsNullOrEmpty(tp.adbPath))
            {
                string devList = RunCmd(tp.adbPath, "devices -l", 3000);
                string sideloadSerial = "";
                string adbSerial = "";
                string[] dlLines = (devList ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mSide = Regex.Match(ln, @"^(\S+)\s+sideload\b", RegexOptions.IgnoreCase);
                    if (mSide.Success && string.IsNullOrEmpty(sideloadSerial))
                    {
                        sideloadSerial = mSide.Groups[1].Value.Trim();
                        continue;
                    }
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b", RegexOptions.IgnoreCase);
                    if (mDev.Success && string.IsNullOrEmpty(adbSerial))
                    {
                        adbSerial = mDev.Groups[1].Value.Trim();
                    }
                }

                if (!string.IsNullOrEmpty(sideloadSerial))
                {
                    Dictionary<string, string> miInfo = MiAssistantAdbClient.ReadDeviceInfo(sideloadSerial);
                    string rawDev = miInfo.ContainsKey("device") ? miInfo["device"] : "";
                    if (!string.IsNullOrEmpty(rawDev))
                    {
                        string rgn;
                        string baseCode = XiaomiFirmwareCatalog.StripRegionSuffix(rawDev, out rgn);
                        string ver = miInfo.ContainsKey("version") ? miInfo["version"] : "";
                        string inferVer = InferXiaomiRegionFromString(ver);
                        if (!string.IsNullOrEmpty(inferVer)) rgn = inferVer;
                        string cName = _miCatalog.LookupCommercialName(baseCode);

                        res["connected"] = true;
                        res["connType"] = "sideload";
                        res["inSideload"] = true;
                        res["serial"] = miInfo.ContainsKey("sn") && !string.IsNullOrEmpty(miInfo["sn"]) ? miInfo["sn"] : sideloadSerial;
                        res["adbSerial"] = sideloadSerial;
                        res["codename"] = baseCode;
                        res["rawDevice"] = rawDev;
                        res["commercialName"] = string.IsNullOrEmpty(cName) ? ("Xiaomi " + baseCode) : cName;
                        res["currentBuild"] = ver;
                        res["codebase"] = miInfo.ContainsKey("codebase") ? miInfo["codebase"] : "";
                        res["branch"] = miInfo.ContainsKey("branch") ? miInfo["branch"] : "";
                        res["romzone"] = miInfo.ContainsKey("romzone") ? miInfo["romzone"] : "2";
                        res["regionHint"] = string.IsNullOrEmpty(rgn) ? "MI" : rgn;
                        res["bootloaderUnlocked"] = null;
                        res["port"] = "Mi Assistant (" + sideloadSerial + ")";
                        res["mode"] = "Recovery Sideload (Ho tro ca khoa BL)";
                        ApplyXiaomiStrategyFields(res, "sideload", null);
                        return res;
                    }
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    string props = RunCmd(tp.adbPath, "-s " + adbSerial + " shell \"getprop ro.product.manufacturer; echo '@@'; getprop ro.product.brand; echo '@@'; getprop ro.miui.ui.version.name; echo '@@'; getprop ro.product.device; echo '@@'; getprop ro.product.marketname; echo '@@'; getprop ro.product.model; echo '@@'; getprop ro.build.version.incremental; echo '@@'; getprop ro.boot.flash.locked; echo '@@'; getprop ro.boot.verifiedbootstate; echo '@@'; getprop ro.boot.vbmeta.device_state; echo '@@'; getprop ro.secureboot.lockstate; echo '@@'; getprop ro.boot.hwc; echo '@@'; dumpsys battery\"", 3500);
                    string[] pl = (props ?? "").Split(new[] { "@@" }, StringSplitOptions.None);
                    string mfr = pl.Length > 0 ? pl[0].Trim().ToLowerInvariant() : "";
                    string brd = pl.Length > 1 ? pl[1].Trim().ToLowerInvariant() : "";
                    string miuiVer = pl.Length > 2 ? pl[2].Trim() : "";
                    bool isXiaomiBrand = mfr.Contains("xiaomi") || brd.Contains("xiaomi") || brd.Contains("redmi") || brd.Contains("poco") || brd.Contains("blackshark") || !string.IsNullOrEmpty(miuiVer);
                    if (!isXiaomiBrand)
                    {
                        string devModelTmp = pl.Length > 5 ? pl[5].Trim() : "";
                        string identified = IdentifyAdbBrand(brd, mfr, devModelTmp, "");
                        if (!string.IsNullOrEmpty(identified))
                        {
                            res["brandMismatch"] = true;
                            res["detectedBrand"] = identified.ToUpperInvariant();
                            res["mismatchMsg"] = string.Format("Dang cam may {0} ({1}) qua ADB — vui long doi sang dung hang {0}!", identified.ToUpperInvariant(), string.IsNullOrEmpty(devModelTmp) ? identified : devModelTmp);
                        }
                    }
                    if (isXiaomiBrand)
                    {
                        string devCode = pl.Length > 3 ? pl[3].Trim().ToLowerInvariant() : "";
                        string mktName = pl.Length > 4 ? pl[4].Trim() : "";
                        string mdlName = pl.Length > 5 ? pl[5].Trim() : "";
                        string incVer = pl.Length > 6 ? pl[6].Trim() : "";
                        string flashLocked = pl.Length > 7 ? pl[7].Trim() : "";
                        string vbState = pl.Length > 8 ? pl[8].Trim() : "";
                        string vbmetaState = pl.Length > 9 ? pl[9].Trim() : "";
                        string secLock = pl.Length > 10 ? pl[10].Trim() : "";
                        string hwc = pl.Length > 11 ? pl[11].Trim() : "";

                        bool? blUnlocked = ParseBootloaderFromProps(flashLocked, vbState, vbmetaState, secLock);

                        string bat = "\u2014";
                        Match mb = Regex.Match(props ?? "", @"level:\s*(\d+)");
                        if (mb.Success) bat = mb.Groups[1].Value + "%";

                        string unusedRgn;
                        string baseCode = XiaomiFirmwareCatalog.StripRegionSuffix(devCode, out unusedRgn);
                        string rgn = InferXiaomiRegionFromString(incVer);
                        if (string.IsNullOrEmpty(rgn)) rgn = InferXiaomiRegionFromString(hwc);
                        if (string.IsNullOrEmpty(rgn)) rgn = "MI";
                        string cName = !string.IsNullOrEmpty(mktName) ? mktName : _miCatalog.LookupCommercialName(baseCode);
                        if (string.IsNullOrEmpty(cName)) cName = string.IsNullOrEmpty(mdlName) ? ("Xiaomi " + baseCode) : mdlName;

                        res["connected"] = true;
                        res["connType"] = "adb";
                        res["adbReady"] = true;
                        res["serial"] = adbSerial;
                        res["codename"] = baseCode;
                        res["commercialName"] = cName;
                        res["currentBuild"] = incVer;
                        res["bootloaderUnlocked"] = blUnlocked;
                        res["bat"] = bat;
                        res["regionHint"] = rgn;
                        res["port"] = "ADB (" + adbSerial + ")";
                        res["mode"] = "Android ADB";
                        ApplyXiaomiStrategyFields(res, "adb", blUnlocked);
                        return res;
                    }
                }
            }

            // 4. Detect Qualcomm EDL 9008 or MediaTek BROM/Preloader via PnP
            try
            {
                using (ManagementObjectSearcher s = new ManagementObjectSearcher("SELECT Name, DeviceID FROM Win32_PnPEntity WHERE Status='OK' AND (Name LIKE '%9008%' OR DeviceID LIKE '%PID_9008%' OR Name LIKE '%MediaTek%' OR DeviceID LIKE '%VID_0E8D%')"))
                {
                    foreach (ManagementObject mo in s.Get())
                    {
                        string name = Convert.ToString(mo["Name"] ?? "");
                        string devId = Convert.ToString(mo["DeviceID"] ?? "").ToUpperInvariant();
                        Match cm = Regex.Match(name, @"\(COM(\d+)\)");
                        string com = cm.Success ? ("COM" + cm.Groups[1].Value) : "USB";

                        if (devId.Contains("PID_9008") || name.IndexOf("9008", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            res["connected"] = true;
                            res["connType"] = "edl9008";
                            res["codename"] = "";
                            res["commercialName"] = "Xiaomi Qualcomm EDL 9008";
                            res["port"] = com + " (QDLoader 9008)";
                            res["mode"] = "Qualcomm EDL 9008";
                            res["edlAuthWarning"] = "Thiet bi dang o Qualcomm EDL 9008 — HyperOS/MIUI doi moi can Xiaomi Auth Server (tai khoan uy quyen hoac box dich vu), khong the nap mien phi qua USB thuong.";
                            ApplyXiaomiStrategyFields(res, "edl9008", null);
                            return res;
                        }
                        if (devId.Contains("VID_0E8D") && (devId.Contains("PID_0003") || devId.Contains("PID_2000") || name.IndexOf("PreLoader", StringComparison.OrdinalIgnoreCase) >= 0 || name.IndexOf("USB Port", StringComparison.OrdinalIgnoreCase) >= 0))
                        {
                            res["connected"] = true;
                            res["connType"] = "mtk_brom";
                            res["codename"] = "";
                            res["commercialName"] = "Xiaomi MediaTek BROM / Preloader";
                            res["port"] = com + " (MTK BROM)";
                            res["mode"] = "MediaTek BROM";
                            res["edlAuthWarning"] = "Thiet bi dang o cong MTK BROM/Preloader — neu khong vao duoc Fastboot/Recovery, viec nap sau co the can Auth/MTK bypass chuyen dung.";
                            ApplyXiaomiStrategyFields(res, "mtk_brom", null);
                            return res;
                        }
                    }
                }
            }
            catch { }

            // 5. Check if a Samsung phone in Download Mode is plugged in -> auto-switch
            if (!res.ContainsKey("brandMismatch"))
            {
                string dlComSam = "", mdmSam = "";
                FindSamsungComPorts(out dlComSam, out mdmSam);
                if (!string.IsNullOrEmpty(dlComSam))
                {
                    res["brandMismatch"] = true;
                    res["detectedBrand"] = "SAMSUNG";
                    res["mismatchMsg"] = "Dang cam may SAMSUNG o Download Mode (" + dlComSam + ") — tu dong chuyen sang dung hang!";
                }
            }

            return res;
        }

        private Dictionary<string, object> CheckXiaomiFw(string codenameRaw, string regionRaw, string connType, string unlockedRaw)
        {
            return CheckXiaomiFw(codenameRaw, regionRaw, connType, unlockedRaw, false);
        }

        private Dictionary<string, object> CheckXiaomiFw(string codenameRaw, string regionRaw, string connType, string unlockedRaw, bool forceRefresh)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            string unused;
            string baseCode = XiaomiFirmwareCatalog.StripRegionSuffix(codenameRaw, out unused);
            res["ok"] = true;
            res["codename"] = baseCode;
            res["regions"] = new object[0];
            if (string.IsNullOrEmpty(baseCode)) return res;

            List<XiaomiFirmwareEntry> list = _miCatalog.FindByCodename(baseCode, forceRefresh);
            Dictionary<string, XiaomiFirmwareEntry[]> byRegion = new Dictionary<string, XiaomiFirmwareEntry[]>(StringComparer.OrdinalIgnoreCase);
            string commName = "";

            for (int i = 0; i < list.Count; i++)
            {
                XiaomiFirmwareEntry e = list[i];
                if (string.IsNullOrEmpty(commName) && !string.IsNullOrEmpty(e.Name))
                {
                    commName = XiaomiFirmwareCatalog.CleanCommercialName(e.Name);
                }
                if (!byRegion.ContainsKey(e.Region))
                {
                    byRegion[e.Region] = new XiaomiFirmwareEntry[2];
                }
                bool isStable = string.Equals(e.Branch, "Stable", StringComparison.OrdinalIgnoreCase);
                int slot = string.Equals(e.Method, "Fastboot", StringComparison.OrdinalIgnoreCase) ? 0 : 1;
                XiaomiFirmwareEntry existing = byRegion[e.Region][slot];
                if (existing == null || (isStable && !string.Equals(existing.Branch, "Stable", StringComparison.OrdinalIgnoreCase)))
                {
                    byRegion[e.Region][slot] = e;
                }
            }

            List<Dictionary<string, object>> regionsOut = new List<Dictionary<string, object>>();
            string[] order = new[] { "MI", "EU", "ID", "TW", "CN", "IN", "RU", "TR", "JP", "KR" };
            List<string> keys = new List<string>();
            for (int i = 0; i < order.Length; i++) if (byRegion.ContainsKey(order[i])) keys.Add(order[i]);
            foreach (string k in byRegion.Keys) if (!keys.Contains(k)) keys.Add(k);

            for (int i = 0; i < keys.Count; i++)
            {
                string rk = keys[i];
                XiaomiFirmwareEntry[] pair = byRegion[rk];
                Dictionary<string, object> ro = new Dictionary<string, object>();
                ro["code"] = rk;
                ro["label"] = XiaomiFirmwareCatalog.RegionLabel(rk);
                ro["fastboot"] = pair[0] != null ? EntryToDict(pair[0]) : null;
                ro["recovery"] = pair[1] != null ? EntryToDict(pair[1]) : null;
                regionsOut.Add(ro);
            }

            string selRegion = (regionRaw ?? "").Trim().ToUpperInvariant();
            if (string.IsNullOrEmpty(selRegion) || !byRegion.ContainsKey(selRegion))
            {
                selRegion = keys.Count > 0 ? keys[0] : "MI";
            }

            bool preferRecovery = string.Equals(connType, "sideload", StringComparison.OrdinalIgnoreCase) || string.Equals(unlockedRaw, "false", StringComparison.OrdinalIgnoreCase);
            res["commercialName"] = string.IsNullOrEmpty(commName) ? ("Xiaomi " + baseCode) : commName;
            res["regions"] = regionsOut.ToArray();
            res["selectedRegion"] = selRegion;
            res["recommendedMethod"] = preferRecovery ? "Recovery" : "Fastboot";

            XiaomiFirmwareEntry recCheck = null;
            if (byRegion.ContainsKey(selRegion))
            {
                recCheck = preferRecovery ? byRegion[selRegion][1] : byRegion[selRegion][0];
            }
            if (recCheck != null)
            {
                Dictionary<string, object> lf = FindXiaomiLocalFirmware(baseCode, recCheck.Version, recCheck.Method, "", "");
                object lfObj;
                if (lf.TryGetValue("localFile", out lfObj) && lfObj != null)
                {
                    res["localFile"] = lfObj;
                }
            }
            if (string.Equals(connType, "sideload", StringComparison.OrdinalIgnoreCase))
            {
                List<Dictionary<string, object>> allowed = new List<Dictionary<string, object>>();
                try
                {
                    ToolPaths tp = LocateTools();
                    if (!string.IsNullOrEmpty(tp.adbPath))
                    {
                        string dl = RunCmd(tp.adbPath, "devices", 2000);
                        Match ms = Regex.Match(dl ?? "", @"^(\S+)\s+sideload\b", RegexOptions.IgnoreCase | RegexOptions.Multiline);
                        if (ms.Success)
                        {
                            Dictionary<string, string> miInfo = MiAssistantAdbClient.ReadDeviceInfo(ms.Groups[1].Value.Trim());
                            if (miInfo.ContainsKey("device") && !string.IsNullOrEmpty(miInfo["device"]))
                            {
                                Dictionary<string, object> ota = MiOtaValidator.RequestOta(miInfo, "");
                                List<Dictionary<string, object>> pkgs = MiOtaValidator.ExtractAllowedPackages(ota);
                                for (int pi = 0; pi < pkgs.Count; pi++)
                                {
                                    Dictionary<string, object> pItem = new Dictionary<string, object>();
                                    string verStr = pkgs[pi].ContainsKey("version") ? Convert.ToString(pkgs[pi]["version"] ?? "") : "";
                                    string fnStr = pkgs[pi].ContainsKey("filename") ? Convert.ToString(pkgs[pi]["filename"] ?? "") : "";
                                    pItem["md5"] = pkgs[pi].ContainsKey("md5") ? Convert.ToString(pkgs[pi]["md5"] ?? "") : "";
                                    pItem["version"] = verStr;
                                    pItem["fileName"] = fnStr;
                                    pItem["erase"] = pkgs[pi].ContainsKey("Erase") ? Convert.ToString(pkgs[pi]["Erase"] ?? "") : "";
                                    if (!string.IsNullOrEmpty(verStr) && !string.IsNullOrEmpty(fnStr))
                                    {
                                        pItem["link"] = "https://cdnorg.d.miui.com/" + verStr + "/" + fnStr;
                                    }
                                    allowed.Add(pItem);
                                }
                            }
                        }
                    }
                }
                catch { }
                res["miotaAllowed"] = allowed.ToArray();
            }
            return res;
        }

        private Dictionary<string, object> EntryToDict(XiaomiFirmwareEntry e)
        {
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["codename"] = e.Codename;
            d["region"] = e.Region;
            d["method"] = e.Method;
            d["branch"] = e.Branch;
            d["version"] = e.Version;
            d["android"] = e.Android;
            d["size"] = e.Size;
            d["md5"] = e.Md5;
            d["link"] = e.Link;
            d["date"] = e.Date;
            d["fileName"] = e.FileName;
            return d;
        }

        private Dictionary<string, object> FindXiaomiLocalFirmware(string codenameRaw, string version, string method, string extraDir, string exactPath)
        {
            string unused;
            string code = XiaomiFirmwareCatalog.StripRegionSuffix(codenameRaw, out unused);
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["codename"] = code;
            res["downloading"] = false;

            if (!string.IsNullOrEmpty(exactPath))
            {
                bool exists = false;
                try
                {
                    if (File.Exists(exactPath))
                    {
                        FileInfo efi = new FileInfo(exactPath);
                        if (efi.Length > 0)
                        {
                            exists = true;
                            Dictionary<string, object> elf = new Dictionary<string, object>();
                            elf["path"] = efi.FullName;
                            elf["name"] = efi.Name;
                            elf["size"] = efi.Length;
                            res["localFile"] = elf;
                        }
                    }
                }
                catch { }
                res["exactExists"] = exists;
                return res;
            }

            if (string.IsNullOrEmpty(code)) return res;

            List<string> dirs = new List<string>();
            if (!string.IsNullOrEmpty(extraDir)) dirs.Add(extraDir);
            if (!string.IsNullOrEmpty(_customSaveDir)) dirs.Add(_customSaveDir);
            dirs.Add(_fwDir);
            dirs.Add(_downloadsDir);
            try
            {
                string desk = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                if (!string.IsNullOrEmpty(desk)) dirs.Add(desk);
            }
            catch { }

            string verUp = (version ?? "").Trim().ToUpperInvariant();
            string codeUp = code.ToUpperInvariant();
            bool wantZip = string.Equals(method, "Recovery", StringComparison.OrdinalIgnoreCase);
            bool wantTgz = string.Equals(method, "Fastboot", StringComparison.OrdinalIgnoreCase);
            FileInfo best = null;

            for (int dIdx = 0; dIdx < dirs.Count; dIdx++)
            {
                string dir = dirs[dIdx];
                if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) continue;
                try
                {
                    string[] files = Directory.GetFiles(dir, "*.*", SearchOption.TopDirectoryOnly);
                    for (int i = 0; i < files.Length; i++)
                    {
                        string fp = files[i];
                        string fn = Path.GetFileName(fp);
                        string upper = fn.ToUpperInvariant();
                        if (!upper.Contains(codeUp) && (string.IsNullOrEmpty(verUp) || !upper.Contains(verUp))) continue;

                        if (upper.EndsWith(".CRDOWNLOAD") || upper.EndsWith(".PART") || upper.EndsWith(".TMP"))
                        {
                            res["downloading"] = true;
                            res["downloadingName"] = fn;
                            continue;
                        }
                        bool isTgz = upper.EndsWith(".TGZ") || upper.EndsWith(".TAR.GZ");
                        bool isZip = upper.EndsWith(".ZIP");
                        if (!isTgz && !isZip) continue;
                        if (wantTgz && !isTgz) continue;
                        if (wantZip && !isZip) continue;
                        if (!string.IsNullOrEmpty(verUp) && !upper.Contains(verUp)) continue;

                        FileInfo fi = new FileInfo(fp);
                        if (fi.Length > 200L * 1024L * 1024L)
                        {
                            if (best == null || fi.LastWriteTimeUtc > best.LastWriteTimeUtc) best = fi;
                        }
                    }
                }
                catch { }
            }

            if (best != null)
            {
                Dictionary<string, object> lf = new Dictionary<string, object>();
                lf["path"] = best.FullName;
                lf["name"] = best.Name;
                lf["size"] = best.Length;
                res["localFile"] = lf;
            }
            return res;
        }

        private Dictionary<string, object> PickXiaomiFirmwareFile()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["cancelled"] = false;

            string selectedPath = "";
            Exception uiErr = null;
            ManualResetEvent done = new ManualResetEvent(false);

            Thread t = new Thread(delegate()
            {
                try
                {
                    using (Form owner = CreateForegroundDialogOwner())
                    using (OpenFileDialog dlg = new OpenFileDialog())
                    {
                        dlg.Title = "Chon goi ROM Xiaomi (.tgz, .zip hoac flash_all*.bat)";
                        dlg.Filter = "Xiaomi ROM (*.tgz;*.tar.gz;*.zip;*.bat)|*.tgz;*.tar.gz;*.zip;*.bat|Tat ca file (*.*)|*.*";
                        dlg.InitialDirectory = (!string.IsNullOrEmpty(_customSaveDir) && Directory.Exists(_customSaveDir))
                            ? _customSaveDir
                            : (Directory.Exists(_downloadsDir) ? _downloadsDir : _fwDir);
                        dlg.Multiselect = false;
                        if (dlg.ShowDialog(owner) == DialogResult.OK) selectedPath = dlg.FileName;
                    }
                }
                catch (Exception ex) { uiErr = ex; }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            done.WaitOne(120000);

            if (uiErr != null) { res["error"] = uiErr.Message; return res; }
            if (string.IsNullOrEmpty(selectedPath)) { res["cancelled"] = true; return res; }
            FileInfo fi = new FileInfo(selectedPath);
            res["ok"] = true;
            res["path"] = fi.FullName;
            res["name"] = fi.Name;
            res["size"] = fi.Length;
            res["isBatScript"] = fi.Name.EndsWith(".bat", StringComparison.OrdinalIgnoreCase);
            return res;
        }

        private Dictionary<string, object> StartXiaomiDownload(Dictionary<string, object> body)
        {
            string url = GetStr(body, "url");
            string fileName = GetStr(body, "fileName");
            string savePath = GetStr(body, "savePath");
            string saveDir = GetStr(body, "saveDir");
            if (string.IsNullOrEmpty(url))
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false;
                err["error"] = "Thieu URL tai ROM Xiaomi.";
                return err;
            }
            lock (_miDlLock)
            {
                if (_miDl.running)
                {
                    Dictionary<string, object> busy = new Dictionary<string, object>();
                    busy["ok"] = true;
                    busy["alreadyRunning"] = true;
                    return busy;
                }
                string cleanName = string.IsNullOrEmpty(fileName) ? Path.GetFileName(new Uri(url).AbsolutePath) : fileName;
                string target = !string.IsNullOrEmpty(savePath) ? savePath : Path.Combine(string.IsNullOrEmpty(saveDir) ? _downloadsDir : saveDir, cleanName);
                _miDl = new DownloadJobState();
                _miDl.running = true;
                _miDl.stage = "Dang ket noi may chu Xiaomi CDN...";
                _miDl.fileName = Path.GetFileName(target);
                _miDl.targetPath = target;
                _miDl.fallbackUrl = url;
                _miDl.updatedAtMs = NowUnixMs();
            }
            string finalTarget;
            lock (_miDlLock) finalTarget = _miDl.targetPath;

            Task.Run(delegate { ExecuteXiaomiDownload(url, finalTarget); });
            Dictionary<string, object> ok = new Dictionary<string, object>();
            ok["ok"] = true;
            ok["targetPath"] = finalTarget;
            return ok;
        }

        private static bool IsOplusCdnUrl(string url)
        {
            string u = (url ?? "").ToLowerInvariant();
            return u.Contains("allawnos.com") || u.Contains("allawntech.com") || u.Contains("allawnofs.com")
                || u.Contains("allawnfs.com") || u.Contains("heytapdownload.com") || u.Contains("oppomobile.com")
                || u.Contains("downloadcheck");
        }

        private static List<string> BuildXiaomiMirrorCandidates(string rawUrl)
        {
            List<string> urls = new List<string>();
            if (string.IsNullOrEmpty(rawUrl)) return urls;
            try
            {
                Uri u = new Uri(rawUrl);
                string host = u.Host.ToLowerInvariant();
                if (host.EndsWith(".d.miui.com") || host == "d.miui.com" || host.Contains("miui-ota-update"))
                {
                    string path = u.PathAndQuery;
                    string[] hosts = (host == "bigota.d.miui.com" || host == "ultimateota.d.miui.com" || host == "airtelbigota.d.miui.com")
                        ? new[] {
                            "https://cdnorg.d.miui.com" + path,
                            "https://bn.d.miui.com" + path,
                            "https://bkt-sgp-miui-ota-update-alisgp.oss-ap-southeast-1.aliyuncs.com" + path
                        }
                        : new[] {
                            rawUrl,
                            "https://cdnorg.d.miui.com" + path,
                            "https://bn.d.miui.com" + path,
                            "https://bkt-sgp-miui-ota-update-alisgp.oss-ap-southeast-1.aliyuncs.com" + path
                        };
                    for (int i = 0; i < hosts.Length; i++)
                    {
                        if (!urls.Contains(hosts[i])) urls.Add(hosts[i]);
                    }
                    return urls;
                }
            }
            catch { }
            urls.Add(rawUrl);
            return urls;
        }

        private static bool IsInvalidFirmwareContentType(string contentType)
        {
            string ct = (contentType ?? "").Trim().ToLowerInvariant();
            return ct.StartsWith("application/json") || ct.StartsWith("text/html") || ct.StartsWith("text/plain") || ct.StartsWith("application/xml") || ct.StartsWith("text/xml");
        }

        private void StreamHttpDownloadToDisk(
            HttpWebRequest req,
            object dlLock,
            DownloadJobState dlState,
            string stageText,
            string partPath,
            string targetPath,
            long minBytes)
        {
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            {
                if (IsInvalidFirmwareContentType(resp.ContentType))
                {
                    string snippet = "";
                    try
                    {
                        using (StreamReader er = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                        {
                            char[] cb = new char[200];
                            int cn = er.Read(cb, 0, cb.Length);
                            if (cn > 0) snippet = new string(cb, 0, cn).Trim();
                        }
                    }
                    catch { }
                    throw new Exception("May chu tra ve du lieu khong hop le (" + resp.ContentType + ")" + (string.IsNullOrEmpty(snippet) ? "" : (": " + snippet)));
                }
                long total = resp.ContentLength;
                if (total > 0 && minBytes > 0 && total < minBytes)
                {
                    throw new Exception("Kich thuoc goi ROM qua nho (" + total + " bytes) — link tai khong hop le.");
                }
                using (Stream netIn = resp.GetResponseStream())
                using (FileStream fs = new FileStream(partPath, FileMode.Create, FileAccess.Write, FileShare.None, 262144))
                {
                    lock (dlLock)
                    {
                        dlState.totalBytes = total;
                        dlState.stage = stageText;
                    }
                    byte[] buf = new byte[262144];
                    long doneBytes = 0;
                    long winBytes = 0;
                    DateTime winStart = DateTime.UtcNow;
                    DateTime lastUi = DateTime.MinValue;
                    string lastSpd = "0 MB/s";

                    while (true)
                    {
                        lock (dlLock) { if (dlState.aborted) throw new OperationCanceledException(); }
                        int nr = netIn.Read(buf, 0, buf.Length);
                        if (nr <= 0) break;
                        fs.Write(buf, 0, nr);
                        doneBytes += nr;
                        winBytes += nr;

                        DateTime now = DateTime.UtcNow;
                        double ws = (now - winStart).TotalSeconds;
                        if (ws >= 0.45)
                        {
                            lastSpd = FirmwareZipExtractor.FormatSize((long)(winBytes / ws)) + "/s";
                            winStart = now;
                            winBytes = 0;
                        }
                        if ((now - lastUi).TotalMilliseconds >= 80)
                        {
                            lastUi = now;
                            double p = total > 0 ? Math.Min(99.9, (doneBytes * 100.0) / total) : 0;
                            lock (dlLock)
                            {
                                dlState.downloadedBytes = doneBytes;
                                dlState.pctExact = Math.Round(p, 1);
                                dlState.pct = (int)Math.Round(p);
                                dlState.speed = lastSpd;
                                dlState.updatedAtMs = NowUnixMs();
                            }
                        }
                    }
                }
            }
            lock (dlLock) { if (dlState.aborted) throw new OperationCanceledException(); }
            FileInfo partFi = new FileInfo(partPath);
            if (!partFi.Exists || (minBytes > 0 && partFi.Length < minBytes))
            {
                try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                throw new Exception("File tai ve khong du dung luong ROM hop le.");
            }
            if (File.Exists(targetPath)) File.Delete(targetPath);
            File.Move(partPath, targetPath);
        }

        private void ExecuteXiaomiDownload(string url, string targetPath)
        {
            string partPath = targetPath + ".part";
            try
            {
                string dir = Path.GetDirectoryName(targetPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);

                List<string> candidates = BuildXiaomiMirrorCandidates(url);
                Exception lastErr = null;
                bool downloadedOk = false;

                for (int ci = 0; ci < candidates.Count; ci++)
                {
                    lock (_miDlLock) { if (_miDl.aborted) throw new OperationCanceledException(); }
                    try
                    {
                        try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                        lock (_miDlLock)
                        {
                            _miDl.stage = ci == 0 ? "Dang ket noi may chu Xiaomi CDN..." : ("Dang thu may chu du phong Xiaomi (" + (ci + 1) + "/" + candidates.Count + ")...");
                            _miDl.updatedAtMs = NowUnixMs();
                        }
                        HttpWebRequest req = (HttpWebRequest)WebRequest.Create(candidates[ci]);
                        req.Method = "GET";
                        req.UserAgent = "Mozilla/5.0";
                        req.Timeout = 30000;
                        req.ReadWriteTimeout = 30000;
                        lock (_miDlLock) _miDl.activeReq = req;
                        StreamHttpDownloadToDisk(req, _miDlLock, _miDl, "Dang tai Firmware Xiaomi...", partPath, targetPath, 1048576L);
                        downloadedOk = true;
                        break;
                    }
                    catch (OperationCanceledException) { throw; }
                    catch (Exception mirrorEx)
                    {
                        lastErr = mirrorEx;
                    }
                }

                if (!downloadedOk)
                {
                    throw (lastErr != null ? lastErr : new Exception("Khong tai duoc ROM Xiaomi tu tat ca may chu CDN."));
                }

                FileInfo finalFi = new FileInfo(targetPath);
                lock (_miDlLock)
                {
                    _miDl.running = false;
                    _miDl.done = true;
                    _miDl.ok = true;
                    _miDl.pct = 100;
                    _miDl.pctExact = 100;
                    _miDl.downloadedBytes = finalFi.Length;
                    _miDl.totalBytes = finalFi.Length;
                    _miDl.speed = "0 MB/s";
                    _miDl.stage = "Da tai xong Firmware Xiaomi!";
                    _miDl.updatedAtMs = NowUnixMs();
                    _miDl.activeReq = null;
                }
            }
            catch (OperationCanceledException)
            {
                try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                lock (_miDlLock)
                {
                    _miDl.running = false;
                    _miDl.done = true;
                    _miDl.ok = false;
                    _miDl.aborted = true;
                    _miDl.stage = "Da huy tai Firmware Xiaomi";
                    _miDl.speed = "0 MB/s";
                    _miDl.activeReq = null;
                }
            }
            catch (Exception ex)
            {
                try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                lock (_miDlLock)
                {
                    _miDl.running = false;
                    _miDl.done = true;
                    _miDl.ok = false;
                    _miDl.error = ex.Message;
                    _miDl.stage = "Loi tai: " + ex.Message;
                    _miDl.speed = "0 MB/s";
                    _miDl.activeReq = null;
                }
            }
        }

        private Dictionary<string, object> GetMiDownloadStatus()
        {
            lock (_miDlLock)
            {
                Dictionary<string, object> d = new Dictionary<string, object>();
                d["running"] = _miDl.running;
                d["done"] = _miDl.done;
                d["ok"] = _miDl.ok;
                d["aborted"] = _miDl.aborted;
                d["error"] = _miDl.error;
                d["stage"] = _miDl.stage;
                d["pct"] = _miDl.pct;
                d["pctExact"] = _miDl.pctExact;
                d["downloadedBytes"] = _miDl.downloadedBytes;
                d["totalBytes"] = _miDl.totalBytes;
                d["speed"] = _miDl.speed;
                d["fileName"] = _miDl.fileName;
                d["targetPath"] = _miDl.targetPath;
                d["fallbackUrl"] = _miDl.fallbackUrl;
                d["updatedAtMs"] = _miDl.updatedAtMs;
                return d;
            }
        }

        private Dictionary<string, object> AbortMiDownload()
        {
            string partPath = "";
            lock (_miDlLock)
            {
                _miDl.aborted = true;
                if (!string.IsNullOrEmpty(_miDl.targetPath)) partPath = _miDl.targetPath + ".part";
                if (_miDl.activeReq != null) { try { _miDl.activeReq.Abort(); } catch { } }
            }
            Task.Run(delegate {
                Thread.Sleep(250);
                try { if (!string.IsNullOrEmpty(partPath) && File.Exists(partPath)) File.Delete(partPath); } catch { }
            });
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        private Dictionary<string, object> RunXiaomiAction(string action, bool confirm)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            ToolPaths tp = LocateTools();
            Dictionary<string, object> cur = DetectXiaomi();
            if (!cur.ContainsKey("connected") || !Convert.ToBoolean(cur["connected"]))
            {
                res["ok"] = false;
                res["error"] = "Chua phat hien thiet bi Xiaomi ket noi qua USB.";
                return res;
            }
            string connType = cur.ContainsKey("connType") ? Convert.ToString(cur["connType"]) : "";
            string ser = cur.ContainsKey("adbSerial") ? Convert.ToString(cur["adbSerial"]) : (cur.ContainsKey("serial") ? Convert.ToString(cur["serial"]) : "");
            if (connType == "edl9008" || connType == "mtk_brom")
            {
                res["ok"] = false;
                res["error"] = "Khong gui duoc lenh khoi dong lai o che do 9008/MTK BROM.";
                return res;
            }

            if (action == "reboot-fastboot")
            {
                if (connType == "sideload") MiAssistantAdbClient.QueryCommand(ser, "reboot:bootloader", 4000);
                else if (connType == "fastboot")
                {
                    if (string.IsNullOrEmpty(tp.fastbootPath)) { res["ok"] = false; res["error"] = "Chua co fastboot.exe."; return res; }
                    RunCmdCombined(tp.fastbootPath, "-s " + ser + " reboot bootloader", 4000);
                }
                else
                {
                    if (string.IsNullOrEmpty(tp.adbPath)) { res["ok"] = false; res["error"] = "Chua co adb.exe."; return res; }
                    RunCmd(tp.adbPath, (string.IsNullOrEmpty(ser) ? "" : ("-s " + ser + " ")) + "reboot bootloader", 4000);
                }
                res["ok"] = true; return res;
            }
            if (action == "reboot-recovery")
            {
                if (connType == "sideload") MiAssistantAdbClient.QueryCommand(ser, "reboot:recovery", 4000);
                else if (connType == "fastboot")
                {
                    if (string.IsNullOrEmpty(tp.fastbootPath)) { res["ok"] = false; res["error"] = "Chua co fastboot.exe."; return res; }
                    RunCmdCombined(tp.fastbootPath, "-s " + ser + " reboot recovery", 4000);
                }
                else
                {
                    if (string.IsNullOrEmpty(tp.adbPath)) { res["ok"] = false; res["error"] = "Chua co adb.exe."; return res; }
                    RunCmd(tp.adbPath, (string.IsNullOrEmpty(ser) ? "" : ("-s " + ser + " ")) + "reboot recovery", 4000);
                }
                res["ok"] = true; return res;
            }
            if (action == "reboot-system")
            {
                if (connType == "sideload") MiAssistantAdbClient.QueryCommand(ser, "reboot:", 4000);
                else if (connType == "fastboot")
                {
                    if (string.IsNullOrEmpty(tp.fastbootPath)) { res["ok"] = false; res["error"] = "Chua co fastboot.exe."; return res; }
                    RunCmdCombined(tp.fastbootPath, "-s " + ser + " reboot", 4000);
                }
                else
                {
                    if (string.IsNullOrEmpty(tp.adbPath)) { res["ok"] = false; res["error"] = "Chua co adb.exe."; return res; }
                    RunCmd(tp.adbPath, (string.IsNullOrEmpty(ser) ? "" : ("-s " + ser + " ")) + "reboot", 4000);
                }
                res["ok"] = true; return res;
            }
            if (action == "format-data")
            {
                if (!confirm) { res["ok"] = false; res["error"] = "Can xac nhan truoc khi Format Data."; return res; }
                if (connType != "sideload") { res["ok"] = false; res["error"] = "Can dua may vao Recovery -> Connect with MIAssistant de Format Data."; return res; }
                string outTxt = MiAssistantAdbClient.QueryCommand(ser, "format-data:", 15000);
                res["ok"] = true; res["output"] = outTxt; return res;
            }
            res["ok"] = false;
            res["error"] = "Lenh Xiaomi khong ho tro: " + action;
            return res;
        }

        private void AddMiFlashLog(string msg)
        {
            lock (_miFlashLock)
            {
                _miFlash.logs.Add(msg);
                if (_miFlash.logs.Count > 250) _miFlash.logs.RemoveAt(0);
            }
            LogLine("[XIAOMI] " + msg);
        }

        private void SetMiFlashProgress(int stage, int part, double pctExact, string spd, string msg, string detail, long bytesDone, long bytesTotal)
        {
            if (pctExact < 0) pctExact = 0;
            if (pctExact > 100) pctExact = 100;
            lock (_miFlashLock)
            {
                _miFlash.stageIdx = stage;
                _miFlash.partIdx = part;
                _miFlash.pctExact = Math.Round(pctExact, 1);
                _miFlash.pct = (int)Math.Round(pctExact);
                _miFlash.speed = spd;
                _miFlash.stageMsg = msg;
                _miFlash.detail = detail ?? "";
                _miFlash.bytesDone = bytesDone;
                _miFlash.bytesTotal = bytesTotal;
                _miFlash.updatedAtMs = NowUnixMs();
            }
        }

        private void FailMiFlash(string err)
        {
            lock (_miFlashLock)
            {
                _miFlash.running = false;
                _miFlash.done = true;
                _miFlash.pass = false;
                _miFlash.error = err;
                _miFlash.stageMsg = err;
                _miFlash.finishedAtMs = NowUnixMs();
                _miFlash.updatedAtMs = _miFlash.finishedAtMs;
            }
            AddMiFlashLog("LOI: " + err);
        }

        private bool IsMiAborted()
        {
            lock (_miFlashLock) return _miFlash.aborted;
        }

        private Dictionary<string, object> StartXiaomiFlash(Dictionary<string, object> body)
        {
            if (IsBackupBusy())
            {
                Dictionary<string, object> busyErr = new Dictionary<string, object>();
                busyErr["ok"] = false;
                busyErr["error"] = "Dang chay Sao luu / Khoi phuc du lieu — hay doi xong hoac bam Dung truoc khi nap ROM.";
                return busyErr;
            }
            string codename = GetStr(body, "codename");
            string build = GetStr(body, "build");
            string dataMode = GetStr(body, "dataMode");
            string localPath = GetStr(body, "localPath");
            string flashKind = GetStr(body, "flashKind");
            bool confirmLock = body.ContainsKey("confirmLock") && (body["confirmLock"] is bool) && (bool)body["confirmLock"];

            if (string.IsNullOrEmpty(localPath) || !File.Exists(localPath))
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false;
                err["error"] = "Chua chon file ROM Xiaomi hop le tren PC.";
                return err;
            }
            if (string.IsNullOrEmpty(flashKind) || string.Equals(flashKind, "auto", StringComparison.OrdinalIgnoreCase))
            {
                Dictionary<string, object> curDev = DetectXiaomi();
                if (curDev.ContainsKey("flashStrategy") && !string.IsNullOrEmpty(Convert.ToString(curDev["flashStrategy"])))
                {
                    flashKind = Convert.ToString(curDev["flashStrategy"]);
                }
                else
                {
                    string low = localPath.ToLowerInvariant();
                    flashKind = (low.EndsWith(".zip") && !low.EndsWith(".tgz")) ? "sideload" : "fastboot";
                }
            }

            string normMode = string.Equals(dataMode, "wipe_lock", StringComparison.OrdinalIgnoreCase)
                ? "wipe_lock"
                : (string.Equals(dataMode, "wipe", StringComparison.OrdinalIgnoreCase) ? "wipe" : "keep");
            if (string.Equals(flashKind, "sideload", StringComparison.OrdinalIgnoreCase) && normMode == "wipe_lock")
            {
                normMode = "wipe";
            }

            lock (_miFlashLock)
            {
                if (_miFlash.running)
                {
                    Dictionary<string, object> busy = new Dictionary<string, object>();
                    busy["ok"] = false;
                    busy["error"] = "Dang chay tien trinh Up ROM Xiaomi.";
                    return busy;
                }
                _miFlash = new FlashJobState();
                _miFlash.running = true;
                _miFlash.model = codename;
                _miFlash.build = build;
                _miFlash.dataMode = normMode;
                _miFlash.stageIdx = 0;
                _miFlash.startedAtMs = NowUnixMs();
                _miFlash.updatedAtMs = _miFlash.startedAtMs;
                _miFlash.stageMsg = "Dang kiem tra thiet bi & goi ROM Xiaomi...";
            }

            Task.Run(delegate { ExecuteXiaomiFlashPipeline(codename, build, normMode, localPath, flashKind, confirmLock); });
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        private void ExecuteXiaomiFlashPipeline(string codename, string build, string dataMode, string localPath, string flashKind, bool confirmLock)
        {
            try
            {
                if (flashKind == "sideload")
                {
                    ExecuteXiaomiSideloadPipeline(codename, localPath, dataMode);
                }
                else
                {
                    ExecuteXiaomiFastbootPipeline(codename, dataMode, localPath, confirmLock);
                }
            }
            catch (OperationCanceledException)
            {
                lock (_miFlashLock)
                {
                    _miFlash.running = false;
                    _miFlash.done = true;
                    _miFlash.pass = false;
                    _miFlash.error = "Da dung theo yeu cau nguoi dung.";
                    _miFlash.stageMsg = "Da dung tien trinh";
                    _miFlash.finishedAtMs = NowUnixMs();
                    _miFlash.updatedAtMs = _miFlash.finishedAtMs;
                }
            }
            catch (Exception ex)
            {
                FailMiFlash(ex.Message);
            }
        }

        private void ExecuteXiaomiSideloadPipeline(string codename, string zipPath, string dataMode)
        {
            if (!zipPath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase) || zipPath.EndsWith(".tgz", StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("Che do Mi Assistant (khoa Bootloader) chi nap duoc file Recovery ROM (.zip), khong nap duoc goi Fastboot (.tgz/.bat).");
            }
            SetMiFlashProgress(0, 0, 2, "0 MB/s", "Dang kiem tra thiet bi Mi Assistant...", Path.GetFileName(zipPath), 0, 0);
            Dictionary<string, object> cur = DetectXiaomi();
            ToolPaths tpSide = LocateTools();
            if (Convert.ToBoolean(cur["connected"]) && !Convert.ToBoolean(cur["inSideload"]))
            {
                string ct = cur.ContainsKey("connType") ? Convert.ToString(cur["connType"]) : "";
                string rSer = cur.ContainsKey("serial") ? Convert.ToString(cur["serial"]) : "";
                if (ct == "adb" && !string.IsNullOrEmpty(tpSide.adbPath))
                {
                    AddMiFlashLog("May dang o Android ADB — tu dong khoi dong vao Recovery de chay Mi Assistant...");
                    RunCmd(tpSide.adbPath, (string.IsNullOrEmpty(rSer) ? "" : ("-s " + rSer + " ")) + "reboot recovery", 4000);
                }
                else if (ct == "fastboot" && !string.IsNullOrEmpty(tpSide.fastbootPath))
                {
                    AddMiFlashLog("May dang o Fastboot (Bootloader khoa) — tu dong khoi dong vao Recovery de chay Mi Assistant...");
                    RunCmdCombined(tpSide.fastbootPath, (string.IsNullOrEmpty(rSer) ? "" : ("-s " + rSer + " ")) + "reboot recovery", 4000);
                }
                else
                {
                    throw new InvalidOperationException("Chua thay may Xiaomi o che do Recovery -> Connect with MIAssistant.");
                }
                for (int w = 0; w < 75; w++)
                {
                    if (IsMiAborted()) throw new OperationCanceledException();
                    SetMiFlashProgress(0, 0, 3, "0 MB/s", "Da dua may vao Recovery — tren dien thoai chon 'Connect with MIAssistant' de tu dong bat dau nap...", "Dang cho ket noi Mi Assistant (" + (w + 1) + "/75)", 0, 0);
                    Thread.Sleep(1200);
                    cur = DetectXiaomi();
                    if (Convert.ToBoolean(cur["connected"]) && Convert.ToBoolean(cur["inSideload"])) break;
                }
            }
            if (!Convert.ToBoolean(cur["connected"]) || !Convert.ToBoolean(cur["inSideload"]))
            {
                throw new InvalidOperationException("Chua thay may Xiaomi o che do Recovery -> Connect with MIAssistant.");
            }
            string ser = Convert.ToString((cur.ContainsKey("adbSerial") && !string.IsNullOrEmpty(Convert.ToString(cur["adbSerial"]))) ? cur["adbSerial"] : cur["serial"]);
            Dictionary<string, string> info = MiAssistantAdbClient.ReadDeviceInfo(ser);

            FileInfo fi = new FileInfo(zipPath);
            AddMiFlashLog("Tinh MD5/SHA1 file Recovery ROM (" + FirmwareZipExtractor.FormatSize(fi.Length) + ")...");
            string md5Hex = "", sha1Hex = "";
            using (MD5 md5 = MD5.Create())
            using (SHA1 sha1 = SHA1.Create())
            using (FileStream fs = new FileStream(zipPath, FileMode.Open, FileAccess.Read, FileShare.Read, 1048576))
            {
                byte[] buf = new byte[1048576];
                long done = 0;
                DateTime lastUi = DateTime.MinValue;
                while (true)
                {
                    if (IsMiAborted()) throw new OperationCanceledException();
                    int n = fs.Read(buf, 0, buf.Length);
                    if (n <= 0) break;
                    md5.TransformBlock(buf, 0, n, null, 0);
                    sha1.TransformBlock(buf, 0, n, null, 0);
                    done += n;
                    DateTime now = DateTime.UtcNow;
                    if ((now - lastUi).TotalMilliseconds >= 80)
                    {
                        lastUi = now;
                        SetMiFlashProgress(0, 0, 2 + (done * 6.0 / Math.Max(1L, fi.Length)), "0 MB/s", "Dang tinh ma kiem tra MD5/SHA1...", FirmwareZipExtractor.FormatSize(done) + " / " + FirmwareZipExtractor.FormatSize(fi.Length), done, fi.Length);
                    }
                }
                md5.TransformFinalBlock(new byte[0], 0, 0);
                sha1.TransformFinalBlock(new byte[0], 0, 0);
                md5Hex = BitConverter.ToString(md5.Hash).Replace("-", "").ToLowerInvariant();
                sha1Hex = BitConverter.ToString(sha1.Hash).Replace("-", "").ToLowerInvariant();
            }

            SetMiFlashProgress(0, 0, 9, "0 MB/s", "Dang xac thuc goi ROM voi may chu Xiaomi...", "miotaV3 validate", fi.Length, fi.Length);
            Dictionary<string, object> ota = MiOtaValidator.RequestOta(info, md5Hex);
            string validateTok = "";
            if (ota != null && ota.ContainsKey("PkgRom") && ota["PkgRom"] is Dictionary<string, object>)
            {
                Dictionary<string, object> pr = (Dictionary<string, object>)ota["PkgRom"];
                if (pr.ContainsKey("Validate")) validateTok = Convert.ToString(pr["Validate"] ?? "");
            }
            if (!string.IsNullOrEmpty(validateTok))
            {
                Dictionary<string, object> claims = MiOtaValidator.DecryptValidateToken(validateTok);
                string svSha = claims.ContainsKey("SHA1") ? Convert.ToString(claims["SHA1"] ?? "").ToLowerInvariant() : "";
                if (!string.IsNullOrEmpty(svSha) && svSha != sha1Hex)
                {
                    throw new InvalidOperationException("SHA1 file ROM khong khop chu ky server Xiaomi.");
                }
            }
            else
            {
                Dictionary<string, object> otaList = MiOtaValidator.RequestOta(info, "");
                List<Dictionary<string, object>> pkgs = MiOtaValidator.ExtractAllowedPackages(otaList);
                for (int i = 0; i < pkgs.Count; i++)
                {
                    string vt = pkgs[i].ContainsKey("Validate") ? Convert.ToString(pkgs[i]["Validate"] ?? "") : "";
                    if (string.IsNullOrEmpty(vt)) continue;
                    try
                    {
                        Dictionary<string, object> cl = MiOtaValidator.DecryptValidateToken(vt);
                        string svSha = cl.ContainsKey("SHA1") ? Convert.ToString(cl["SHA1"] ?? "").ToLowerInvariant() : "";
                        if (svSha == sha1Hex) { validateTok = vt; break; }
                    }
                    catch { }
                }
                if (string.IsNullOrEmpty(validateTok))
                {
                    throw new InvalidOperationException("May chu Xiaomi tu choi file ROM nay cho may khoa BL (sai vung ROM, thap phien ban, hoac khong phai Recovery ROM chinh hang).");
                }
            }

            bool isWipe = string.Equals(dataMode, "wipe", StringComparison.OrdinalIgnoreCase) || string.Equals(dataMode, "wipe_lock", StringComparison.OrdinalIgnoreCase);
            if (isWipe)
            {
                AddMiFlashLog("Xac thuc ROM hop le! Dang chay trang (Format Data) qua Mi Assistant...");
                SetMiFlashProgress(0, 0, 10, "0 MB/s", "Dang chay trang (Format Data) qua Mi Assistant...", "format-data:", 0, 0);
                string fmtOut = "";
                try
                {
                    fmtOut = MiAssistantAdbClient.QueryCommand(ser, "format-data:", 30000);
                }
                catch (Exception fex)
                {
                    throw new InvalidOperationException("Khong the tu Format Data qua Mi Assistant (" + fex.Message + "). Hay chon Wipe Data thu cong tren Recovery roi nap lai.");
                }
                if (!string.IsNullOrEmpty(fmtOut) &&
                    (fmtOut.IndexOf("fail", StringComparison.OrdinalIgnoreCase) >= 0 || fmtOut.IndexOf("error", StringComparison.OrdinalIgnoreCase) >= 0))
                {
                    throw new InvalidOperationException("Mi Recovery tu choi lenh Format Data (" + fmtOut + "). Hay chon Wipe Data thu cong tren Recovery roi nap lai.");
                }
                AddMiFlashLog("Da Format Data thanh cong" + (string.IsNullOrEmpty(fmtOut) ? "." : (": " + fmtOut)));
                Thread.Sleep(1500);
                Dictionary<string, object> afterFmt = DetectXiaomi();
                if (!Convert.ToBoolean(afterFmt["connected"]) || !Convert.ToBoolean(afterFmt["inSideload"]))
                {
                    for (int fw = 0; fw < 45; fw++)
                    {
                        if (IsMiAborted()) throw new OperationCanceledException();
                        SetMiFlashProgress(0, 0, 11, "0 MB/s", "Da xoa sach — cho may san sang Mi Assistant... (" + (fw + 1) + "/45s)", "Neu may thoat, chon lai 'Connect with MIAssistant' tren dien thoai", 0, 0);
                        Thread.Sleep(1000);
                        afterFmt = DetectXiaomi();
                        if (Convert.ToBoolean(afterFmt["connected"]) && Convert.ToBoolean(afterFmt["inSideload"])) break;
                    }
                    if (!Convert.ToBoolean(afterFmt["connected"]) || !Convert.ToBoolean(afterFmt["inSideload"]))
                    {
                        throw new InvalidOperationException("Da xoa sach du lieu (Format Data) nhung may chua quay lai 'Connect with MIAssistant'. Hay chon lai tren dien thoai roi bam Bat dau (chon Giu du lieu vi may da duoc xoa sach).");
                    }
                }
                ser = Convert.ToString((afterFmt.ContainsKey("adbSerial") && !string.IsNullOrEmpty(Convert.ToString(afterFmt["adbSerial"]))) ? afterFmt["adbSerial"] : afterFmt["serial"]);
            }

            AddMiFlashLog("Xac thuc Xiaomi miotaV3 thanh cong! Bat dau nap qua Mi Assistant...");
            bool ok = MiAssistantAdbClient.RunSideload(
                ser,
                zipPath,
                validateTok,
                IsMiAborted,
                delegate(int phase, double pct, long doneB, long totB, string spd, string msg)
                {
                    int stgIdx = phase == 1 ? 1 : 2;
                    int pIdx = phase == 1 ? 1 : 3;
                    SetMiFlashProgress(stgIdx, pIdx, pct, spd, msg, FirmwareZipExtractor.FormatSize(doneB) + " / " + FirmwareZipExtractor.FormatSize(totB), doneB, totB);
                },
                AddMiFlashLog
            );
            if (!ok || IsMiAborted()) throw new OperationCanceledException();

            lock (_miFlashLock)
            {
                _miFlash.running = false;
                _miFlash.done = true;
                _miFlash.pass = true;
                _miFlash.stageIdx = 3;
                _miFlash.partIdx = 5;
                _miFlash.pct = 100;
                _miFlash.pctExact = 100;
                _miFlash.speed = "0 MB/s";
                _miFlash.stageMsg = isWipe
                    ? "Da chay trang & nap ROM Xiaomi thanh cong (PASS!)"
                    : "Hoan tat nap ROM Xiaomi giu du lieu (PASS!)";
                _miFlash.detail = isWipe
                    ? "Da xoa sach (Format Data) va nap xong ROM — thiet bi dang tu khoi dong lai."
                    : "Da nap xong ROM (giu du lieu) — thiet bi dang tu khoi dong lai.";
                _miFlash.finishedAtMs = NowUnixMs();
                _miFlash.updatedAtMs = _miFlash.finishedAtMs;
            }
            AddMiFlashLog("PASS! Nap Mi Assistant thanh cong.");
        }

        private void ExecuteXiaomiFastbootPipeline(string codenameHint, string dataMode, string localPath, bool confirmLock)
        {
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.fastbootPath))
            {
                throw new InvalidOperationException("Chua co fastboot.exe trong Bridge PC. Bam 'Cai ADB / Fastboot' truoc.");
            }
            SetMiFlashProgress(0, 0, 2, "0 MB/s", "Dang kiem tra Fastboot, Bootloader & Anti-Rollback...", Path.GetFileName(localPath), 0, 0);
            Dictionary<string, object> cur = DetectXiaomi();
            if (Convert.ToBoolean(cur["connected"]) && !Convert.ToBoolean(cur["inFastboot"]) && cur.ContainsKey("adbReady") && Convert.ToBoolean(cur["adbReady"]))
            {
                if (cur["bootloaderUnlocked"] != null && !Convert.ToBoolean(cur["bootloaderUnlocked"]))
                {
                    throw new InvalidOperationException("Bootloader dang KHOA! Khong the nap ROM Fastboot (.tgz). Hay dung che do Mi Assistant Recovery (.zip).");
                }
                if (string.IsNullOrEmpty(tp.adbPath))
                {
                    throw new InvalidOperationException("Chua co adb.exe de tu dua may tu Android ADB sang Fastboot Mode.");
                }
                string adbSer = Convert.ToString(cur["serial"]);
                AddMiFlashLog("May dang o Android ADB (Bootloader da Unlock) — tu dong dua sang Fastboot Mode...");
                RunCmd(tp.adbPath, (string.IsNullOrEmpty(adbSer) ? "" : ("-s " + adbSer + " ")) + "reboot bootloader", 4000);
                for (int w = 0; w < 30; w++)
                {
                    if (IsMiAborted()) throw new OperationCanceledException();
                    SetMiFlashProgress(0, 0, 3, "0 MB/s", "Dang tu dong dua may sang Fastboot Mode...", "Cho cong Fastboot USB (" + (w + 1) + "/30s)", 0, 0);
                    Thread.Sleep(1000);
                    cur = DetectXiaomi();
                    if (Convert.ToBoolean(cur["connected"]) && Convert.ToBoolean(cur["inFastboot"])) break;
                }
            }
            if (!Convert.ToBoolean(cur["connected"]) || !Convert.ToBoolean(cur["inFastboot"]))
            {
                throw new InvalidOperationException("Chua thay thiet bi Xiaomi o che do FASTBOOT.");
            }
            if (cur["bootloaderUnlocked"] == null || !Convert.ToBoolean(cur["bootloaderUnlocked"]))
            {
                throw new InvalidOperationException("Bootloader dang KHOA! Khong the nap ROM Fastboot (.tgz). Hay Unlock Bootloader hoac dung che do Mi Assistant Recovery (.zip).");
            }

            string fbSerial = Convert.ToString(cur["serial"]);
            string devProduct = Convert.ToString(cur["codename"] ?? "").ToLowerInvariant();
            int devAnti = cur.ContainsKey("anti") ? Convert.ToInt32(cur["anti"]) : -1;

            string workRoot = localPath.EndsWith(".bat", StringComparison.OrdinalIgnoreCase)
                ? (Path.GetDirectoryName(localPath) ?? "")
                : Path.Combine(_workDir, "mi_" + Path.GetFileNameWithoutExtension(localPath).Replace(".tar", ""));

            if (localPath.EndsWith(".tgz", StringComparison.OrdinalIgnoreCase) || localPath.EndsWith(".tar.gz", StringComparison.OrdinalIgnoreCase))
            {
                DateTime winStart = DateTime.UtcNow;
                long prevB = 0;
                string lastSpd = "0 MB/s";
                AddMiFlashLog("Giai nen goi Fastboot (.tgz) ra " + workRoot + "...");
                bool exOk = FirmwareTgzExtractor.ExtractWithProgress(localPath, workRoot, delegate(long doneB, long totB, string curFile) {
                    double pct = totB > 0 ? (2.0 + (doneB * 23.0 / totB)) : 10.0;
                    DateTime now = DateTime.UtcNow;
                    double ds = (now - winStart).TotalSeconds;
                    if (ds >= 0.45 && doneB >= prevB)
                    {
                        lastSpd = FirmwareZipExtractor.FormatSize((long)((doneB - prevB) / ds)) + "/s";
                        prevB = doneB;
                        winStart = now;
                    }
                    SetMiFlashProgress(1, 0, pct, lastSpd, "Dang giai nen goi Fastboot ROM (.tgz)...", curFile + " · " + FirmwareZipExtractor.FormatSize(doneB) + " / " + FirmwareZipExtractor.FormatSize(totB), doneB, totB);
                }, IsMiAborted);
                if (!exOk || IsMiAborted()) throw new OperationCanceledException();
            }
            else if (localPath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("File .zip la Recovery ROM — vui long dua may vao Mi Assistant hoac chon file Fastboot .tgz/.bat.");
            }

            string batPath = XiaomiFastbootScriptParser.ResolveScriptPath(localPath, workRoot, dataMode);
            if (string.IsNullOrEmpty(batPath))
            {
                throw new InvalidOperationException(dataMode == "keep"
                    ? "Goi ROM khong co kich ban giu du lieu (flash_all_except_storage.bat). Khong tu chuyen sang xoa sach de bao ve du lieu khach!"
                    : "Khong tim thay kich ban nap .bat phu hop trong goi ROM Fastboot.");
            }

            XiaomiFastbootPlan plan = XiaomiFastbootScriptParser.Parse(batPath, dataMode, confirmLock);
            if ((dataMode == "wipe" || dataMode == "wipe_lock") && !plan.HasWipeCommand)
            {
                throw new InvalidOperationException("Kich ban .bat khong chua lenh xoa du lieu (userdata/metadata) de chay trang. Hay chon goi ROM day du hoac file flash_all.bat!");
            }
            if (dataMode == "wipe_lock" && !plan.HasLockCommand)
            {
                throw new InvalidOperationException("Kich ban .bat khong chua lenh khoa Bootloader (flash_all_lock.bat).");
            }
            if (!string.IsNullOrEmpty(plan.ExpectedProductPattern) && !string.IsNullOrEmpty(devProduct))
            {
                bool prodOk = Regex.IsMatch(devProduct, "^(" + plan.ExpectedProductPattern + ")$", RegexOptions.IgnoreCase);
                if (!prodOk)
                {
                    throw new InvalidOperationException(string.Format("Sai ma may! Thiet bi la '{0}' nhung ROM nay danh cho '{1}'.", devProduct, plan.ExpectedProductPattern));
                }
            }
            if (devAnti >= 0 && plan.RomAntiVersion >= 0 && devAnti > plan.RomAntiVersion)
            {
                throw new InvalidOperationException(string.Format("CHAN HA CAP ANTI-ROLLBACK (ARB)! May dang o anti={0} > ROM anti={1}. Nap vao se gay hard-brick!", devAnti, plan.RomAntiVersion));
            }
            if (plan.Steps.Count == 0)
            {
                throw new InvalidOperationException("Kich ban nap .bat khong co lenh fastboot nao hop le.");
            }

            AddMiFlashLog(string.Format("Bat dau nap {0} buoc tu {1} (tong {2})...", plan.Steps.Count, Path.GetFileName(batPath), FirmwareZipExtractor.FormatSize(plan.TotalBytes)));
            long bytesFlashed = 0;
            long totalBytes = Math.Max(1L, plan.TotalBytes);

            for (int si = 0; si < plan.Steps.Count; si++)
            {
                if (IsMiAborted()) throw new OperationCanceledException();
                XiaomiFastbootStep step = plan.Steps[si];
                double basePct = 26.0 + ((double)bytesFlashed * 71.0 / totalBytes);
                int partUiIdx = step.IsReboot ? 5 : (step.Partition.Contains("super") ? 4 : (step.Partition.Contains("modem") ? 3 : (step.Partition.Contains("boot") || step.Partition.Contains("vbmeta") ? 2 : 1)));
                SetMiFlashProgress(2, partUiIdx, basePct, "Fastboot", "Dang chay (" + (si + 1) + "/" + plan.Steps.Count + "): " + step.DisplayLabel, Path.GetFileName(batPath), bytesFlashed, totalBytes);
                AddMiFlashLog("[" + (si + 1) + "/" + plan.Steps.Count + "] fastboot " + step.DisplayLabel);

                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = tp.fastbootPath;
                psi.Arguments = "-s " + fbSerial + " " + step.RawArgs;
                psi.WorkingDirectory = plan.BatDir;
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;

                StringBuilder errBuf = new StringBuilder();
                using (Process p = Process.Start(psi))
                {
                    lock (_miFlashLock) _miFlash.activeProc = p;
                    p.OutputDataReceived += delegate(object s, DataReceivedEventArgs e)
                    {
                        if (!string.IsNullOrWhiteSpace(e.Data)) errBuf.AppendLine(e.Data);
                    };
                    p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e)
                    {
                        if (string.IsNullOrWhiteSpace(e.Data)) return;
                        errBuf.AppendLine(e.Data);
                        Match ms = Regex.Match(e.Data, @"\((\d+)/(\d+)\)");
                        if (ms.Success && step.ByteSize > 0)
                        {
                            long curChunk, totChunk;
                            if (long.TryParse(ms.Groups[1].Value, out curChunk) && long.TryParse(ms.Groups[2].Value, out totChunk) && totChunk > 0)
                            {
                                long approx = bytesFlashed + (long)((double)step.ByteSize * Math.Min(curChunk, totChunk) / totChunk);
                                double pNow = 26.0 + ((double)approx * 71.0 / totalBytes);
                                SetMiFlashProgress(2, partUiIdx, pNow, "Fastboot", "Dang nap " + step.Partition + " (" + curChunk + "/" + totChunk + ")...", FirmwareZipExtractor.FormatSize(approx) + " / " + FirmwareZipExtractor.FormatSize(totalBytes), approx, totalBytes);
                            }
                        }
                    };
                    p.BeginOutputReadLine();
                    p.BeginErrorReadLine();
                    while (!p.WaitForExit(250))
                    {
                        if (IsMiAborted())
                        {
                            try { p.Kill(); } catch { }
                            throw new OperationCanceledException();
                        }
                    }
                    p.WaitForExit();
                    lock (_miFlashLock) _miFlash.activeProc = null;
                    if (p.ExitCode != 0)
                    {
                        throw new InvalidOperationException("Lenh Fastboot that bai o buoc '" + step.DisplayLabel + "': " + errBuf.ToString().Trim());
                    }
                }
                bytesFlashed += step.ByteSize;
            }

            lock (_miFlashLock)
            {
                _miFlash.running = false;
                _miFlash.done = true;
                _miFlash.pass = true;
                _miFlash.stageIdx = 3;
                _miFlash.partIdx = 6;
                _miFlash.pct = 100;
                _miFlash.pctExact = 100;
                _miFlash.speed = "0 MB/s";
                _miFlash.stageMsg = "Hoan tat nap ROM Fastboot Xiaomi (PASS!)";
                _miFlash.detail = dataMode == "wipe_lock"
                    ? "Da chay trang & khoa Bootloader — thiet bi dang khoi dong lai"
                    : (dataMode == "wipe"
                        ? "Da chay trang (giu BL mo) — thiet bi dang khoi dong lai"
                        : "Da nap ROM giu du lieu — thiet bi dang khoi dong lai");
                _miFlash.finishedAtMs = NowUnixMs();
                _miFlash.updatedAtMs = _miFlash.finishedAtMs;
            }
            AddMiFlashLog("PASS! Hoan tat nap ROM Fastboot Xiaomi.");
        }

        private Dictionary<string, object> GetMiFlashStatus()
        {
            lock (_miFlashLock)
            {
                Dictionary<string, object> res = new Dictionary<string, object>();
                res["running"] = _miFlash.running;
                res["done"] = _miFlash.done;
                res["pass"] = _miFlash.pass;
                res["error"] = _miFlash.error;
                res["model"] = _miFlash.model;
                res["build"] = _miFlash.build;
                res["dataMode"] = _miFlash.dataMode;
                res["stageIdx"] = _miFlash.stageIdx;
                res["partIdx"] = _miFlash.partIdx;
                res["pct"] = _miFlash.pct;
                res["pctExact"] = _miFlash.pctExact;
                res["speed"] = _miFlash.speed;
                res["stageMsg"] = _miFlash.stageMsg;
                res["detail"] = _miFlash.detail;
                res["bytesDone"] = _miFlash.bytesDone;
                res["bytesTotal"] = _miFlash.bytesTotal;
                res["startedAtMs"] = _miFlash.startedAtMs;
                res["finishedAtMs"] = _miFlash.finishedAtMs;
                res["updatedAtMs"] = _miFlash.updatedAtMs;
                res["logs"] = _miFlash.logs.ToArray();
                return res;
            }
        }

        private Dictionary<string, object> AbortMiFlash()
        {
            lock (_miFlashLock)
            {
                _miFlash.aborted = true;
                if (_miFlash.activeProc != null) { try { _miFlash.activeProc.Kill(); } catch { } }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        private Dictionary<string, object> ClearMiFlashState()
        {
            bool cleared = false;
            lock (_miFlashLock)
            {
                if (!_miFlash.running)
                {
                    _miFlash = new FlashJobState();
                    cleared = true;
                }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["cleared"] = cleared;
            return res;
        }

        // ==================== MULTI-OEM ENGINE (OPPO / VIVO / REALME / HONOR v2.4.0) ====================

        public static Dictionary<string, object> ResolveOemStrategy(string brandRaw, string connTypeRaw, object unlockedObj)
        {
            string brand = (brandRaw ?? "").Trim().ToLowerInvariant();
            string ct = (connTypeRaw ?? "").Trim().ToLowerInvariant();
            bool? unlocked = null;
            if (unlockedObj is bool) unlocked = (bool)unlockedObj;

            Dictionary<string, object> s = new Dictionary<string, object>();
            s["allowedFastboot"] = false;
            s["allowedSideload"] = false;
            s["allowedDload"] = false;
            s["isEdl"] = false;

            if (ct == "edl9008" || ct == "mtk_brom" || ct == "huawei_com1")
            {
                s["mode"] = "edl_blocked";
                s["isEdl"] = true;
                string authKind = brand == "honor" ? "Honor/Huawei Auth Server" : (brand == "vivo" ? "Vivo Auth / Tool" : "OPlus Auth Server");
                s["label"] = "Cong cuu boot (Can " + authKind + ")";
                s["warning"] = "Thiet bi dang o che do cuu boot muc thap — can " + authKind + " hoac box dich vu.";
                return s;
            }

            if (ct == "sideload")
            {
                s["mode"] = "sideload";
                s["allowedSideload"] = true;
                s["allowedDload"] = (brand == "honor");
                s["label"] = "ADB Sideload (Ho tro BL khoa)";
                s["warning"] = "";
                return s;
            }

            if (unlocked.HasValue && unlocked.Value)
            {
                s["mode"] = "fastboot";
                s["allowedFastboot"] = true;
                s["allowedSideload"] = true;
                s["allowedDload"] = (brand == "honor");
                s["label"] = "Bootloader da Unlock -> Fastboot + OTA";
                s["warning"] = "";
                return s;
            }

            s["allowedFastboot"] = false;
            s["allowedSideload"] = true;
            s["allowedDload"] = (brand == "honor");
            if (brand == "honor")
            {
                s["mode"] = "dload_otg";
                s["label"] = (unlocked.HasValue && !unlocked.Value)
                    ? "Bootloader dang Khoa -> Chuan bi USB OTG dload (UPDATE.APP) hoac Sideload"
                    : "Chua mo BL -> Chuan bi USB OTG dload (UPDATE.APP) hoac Sideload";
            }
            else
            {
                s["mode"] = "sideload";
                s["label"] = (unlocked.HasValue && !unlocked.Value)
                    ? "Bootloader dang Khoa -> Chi cho phep OTA Push / ADB Sideload"
                    : "Chua xac nhan Unlock BL -> Chi cho phep OTA Push / ADB Sideload";
            }
            s["warning"] = "";
            return s;
        }

        private List<Dictionary<string, object>> EnumerateRemovableDrives()
        {
            List<Dictionary<string, object>> list = new List<Dictionary<string, object>>();
            try
            {
                DriveInfo[] drives = DriveInfo.GetDrives();
                for (int i = 0; i < drives.Length; i++)
                {
                    DriveInfo di = drives[i];
                    if (di.DriveType != DriveType.Removable || !di.IsReady) continue;
                    Dictionary<string, object> item = new Dictionary<string, object>();
                    string root = di.RootDirectory.FullName;
                    item["root"] = root;
                    item["label"] = string.IsNullOrEmpty(di.VolumeLabel) ? root : (root + " (" + di.VolumeLabel + ")");
                    item["freeBytes"] = di.AvailableFreeSpace;
                    item["freeText"] = FirmwareZipExtractor.FormatSize(di.AvailableFreeSpace);
                    list.Add(item);
                }
            }
            catch { }
            return list;
        }

        private static string GetOemPortalUrl(string brand, string model)
        {
            string b = (brand ?? "").Trim().ToLowerInvariant();
            if (b == "oppo") return "https://support.oppo.com/vn/software-update/";
            if (b == "realme") return "https://www.realme.com/vn/support/software-update";
            if (b == "vivo") return "https://www.vivo.com/vn/support/system-update";
            if (b == "honor") return "https://www.honor.com/vn/support/";
            return "https://www.google.com/search?q=" + Uri.EscapeDataString(b + " " + (model ?? "") + " firmware");
        }

        private Dictionary<string, object> DetectOemDevice(string brandRaw)
        {
            string brand = (brandRaw ?? "oppo").Trim().ToLowerInvariant();
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["connected"] = false;
            res["brand"] = brand;
            res["connType"] = "";
            res["inFastboot"] = false;
            res["inSideload"] = false;
            res["adbReady"] = false;
            res["removableDrives"] = (brand == "honor") ? EnumerateRemovableDrives().ToArray() : new object[0];

            ToolPaths tp = LocateTools();

            // 1. Check Fastboot
            if (!string.IsNullOrEmpty(tp.fastbootPath))
            {
                string fbDev = RunCmdCombined(tp.fastbootPath, "devices", 2500);
                Match fm = Regex.Match(fbDev ?? "", @"^(\S+)\s+fastboot\b", RegexOptions.IgnoreCase | RegexOptions.Multiline);
                if (fm.Success)
                {
                    string fbSerial = fm.Groups[1].Value.Trim();
                    string infoTxt = RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar product", 2500) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar unlocked", 2500) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar current-slot", 2000) + "\n" +
                                     RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem device-info", 2000);
                    if (brand == "honor")
                    {
                        infoTxt += "\n" + RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem get-product-model", 2000) +
                                   "\n" + RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem get-build-number", 2000) +
                                   "\n" + RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem get-bootinfo", 2000) +
                                   "\n" + RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " oem lock-state info", 2000) +
                                   "\n" + RunCmdCombined(tp.fastbootPath, "-s " + fbSerial + " getvar vendorcountry", 2000);
                    }

                    string prod = "";
                    Match mp = Regex.Match(infoTxt, @"product:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (mp.Success) prod = mp.Groups[1].Value.Trim();
                    Match mpm = Regex.Match(infoTxt, @"(?:model:|get-product-model:)\s*([^\r\n]+)", RegexOptions.IgnoreCase);
                    string modelName = mpm.Success ? mpm.Groups[1].Value.Replace("(bootloader)", "").Trim() : prod;

                    string fbBrand = IdentifyBrandFromUsbVid(GetConnectedUsbDeviceIds(), string.IsNullOrEmpty(modelName) ? prod : modelName);
                    if (string.IsNullOrEmpty(fbBrand) && _miCatalog != null && !string.IsNullOrEmpty(prod) && !string.IsNullOrEmpty(_miCatalog.LookupCommercialName(prod)))
                    {
                        fbBrand = "xiaomi";
                    }
                    if (!string.IsNullOrEmpty(fbBrand) && fbBrand != brand)
                    {
                        res["brandMismatch"] = true;
                        res["detectedBrand"] = fbBrand.ToUpperInvariant();
                        res["mismatchMsg"] = string.Format("Dang cam may {0} ({1}) qua Fastboot — tu dong chuyen sang dung hang!", fbBrand.ToUpperInvariant(), string.IsNullOrEmpty(modelName) ? fbBrand : modelName);
                        return res;
                    }

                    Match mbn = Regex.Match(infoTxt, @"(?:build number:|get-build-number:)\s*([^\r\n]+)", RegexOptions.IgnoreCase);
                    string buildVer = mbn.Success ? mbn.Groups[1].Value.Replace("(bootloader)", "").Trim() : "";
                    Match mvc = Regex.Match(infoTxt, @"vendorcountry:\s*(\S+)", RegexOptions.IgnoreCase);
                    string regionHint = mvc.Success ? mvc.Groups[1].Value.Trim().ToUpperInvariant() : "";

                    bool? blUnlocked = null;
                    Match mu = Regex.Match(infoTxt, @"unlocked:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (mu.Success)
                    {
                        string uv = mu.Groups[1].Value.Trim().ToLowerInvariant();
                        if (uv == "yes" || uv == "true" || uv == "1") blUnlocked = true;
                        else if (uv == "no" || uv == "false" || uv == "0") blUnlocked = false;
                    }
                    else if (Regex.IsMatch(infoTxt, @"Device unlocked:\s*true|FB LockState:\s*UNLOCKED|USER LockState:\s*UNLOCKED", RegexOptions.IgnoreCase)
                             && !Regex.IsMatch(infoTxt, @"Device unlocked:\s*false|FB LockState:\s*LOCKED|USER LockState:\s*LOCKED", RegexOptions.IgnoreCase))
                    {
                        blUnlocked = true;
                    }
                    else if (Regex.IsMatch(infoTxt, @"Device unlocked:\s*false|FB LockState:\s*LOCKED|USER LockState:\s*LOCKED|\bLOCKED\b", RegexOptions.IgnoreCase))
                    {
                        blUnlocked = false;
                    }

                    string slot = "";
                    Match ms = Regex.Match(infoTxt, @"current-slot:\s*(\S+)", RegexOptions.IgnoreCase);
                    if (ms.Success) slot = ms.Groups[1].Value.Trim();

                    Dictionary<string, object> st = ResolveOemStrategy(brand, "fastboot", blUnlocked);
                    res["connected"] = true;
                    res["connType"] = "fastboot";
                    res["inFastboot"] = true;
                    res["serial"] = fbSerial;
                    res["model"] = string.IsNullOrEmpty(modelName) ? prod : modelName;
                    res["codename"] = prod;
                    res["commercialName"] = string.IsNullOrEmpty(modelName) ? (brand.ToUpperInvariant() + " Fastboot") : modelName;
                    res["currentBuild"] = buildVer;
                    res["regionHint"] = regionHint;
                    res["bootloaderUnlocked"] = blUnlocked;
                    res["slot"] = slot;
                    res["port"] = "Fastboot (" + fbSerial + ")";
                    res["mode"] = "Fastboot USB";
                    res["strategy"] = st;
                    return res;
                }
            }

            // 2 & 3. Check ADB Sideload or normal Android ADB
            if (!string.IsNullOrEmpty(tp.adbPath))
            {
                string devList = RunCmd(tp.adbPath, "devices -l", 3000);
                string sideloadSerial = "";
                string adbSerial = "";
                string[] dlLines = (devList ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mSide = Regex.Match(ln, @"^(\S+)\s+sideload\b", RegexOptions.IgnoreCase);
                    if (mSide.Success && string.IsNullOrEmpty(sideloadSerial)) { sideloadSerial = mSide.Groups[1].Value.Trim(); continue; }
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b", RegexOptions.IgnoreCase);
                    if (mDev.Success && string.IsNullOrEmpty(adbSerial)) { adbSerial = mDev.Groups[1].Value.Trim(); }
                }

                if (!string.IsNullOrEmpty(sideloadSerial))
                {
                    string slBrand = IdentifyBrandFromUsbVid(GetConnectedUsbDeviceIds(), "");
                    if (string.IsNullOrEmpty(slBrand))
                    {
                        try
                        {
                            Dictionary<string, string> miInfo = MiAssistantAdbClient.ReadDeviceInfo(sideloadSerial);
                            if (miInfo != null && miInfo.ContainsKey("device") && !string.IsNullOrEmpty(miInfo["device"]))
                            {
                                slBrand = "xiaomi";
                            }
                        }
                        catch { }
                    }
                    if (!string.IsNullOrEmpty(slBrand) && slBrand != brand)
                    {
                        res["brandMismatch"] = true;
                        res["detectedBrand"] = slBrand.ToUpperInvariant();
                        res["mismatchMsg"] = string.Format("Dang cam may {0} o che do Recovery Sideload — tu dong chuyen sang dung hang!", slBrand.ToUpperInvariant());
                        return res;
                    }

                    Dictionary<string, object> st = ResolveOemStrategy(brand, "sideload", null);
                    res["connected"] = true;
                    res["connType"] = "sideload";
                    res["inSideload"] = true;
                    res["serial"] = sideloadSerial;
                    res["model"] = brand.ToUpperInvariant() + " Sideload";
                    res["commercialName"] = brand.ToUpperInvariant() + " Recovery (ADB Sideload)";
                    res["bootloaderUnlocked"] = null;
                    res["port"] = "Recovery Sideload (" + sideloadSerial + ")";
                    res["mode"] = "ADB Sideload";
                    res["strategy"] = st;
                    return res;
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    string sp = "-s " + adbSerial + " ";
                    string propsRaw = RunCmd(
                        tp.adbPath,
                        sp + "shell \"getprop ro.product.brand; echo '@@'; getprop ro.product.manufacturer; echo '@@'; getprop ro.product.model; echo '@@'; getprop ro.product.device; echo '@@'; getprop ro.oppo.market.name; echo '@@'; getprop ro.vendor.oplus.market.name; echo '@@'; getprop ro.vivo.market.name; echo '@@'; getprop ro.config.marketing_name; echo '@@'; getprop msc.config.marketing_name; echo '@@'; getprop ro.build.version.ota; echo '@@'; getprop ro.vivo.product.version; echo '@@'; getprop ro.comp.real.hl.product_base_version; echo '@@'; getprop ro.build.display.id; echo '@@'; getprop ro.oplus.regionmark; echo '@@'; getprop ro.vivo.country.code; echo '@@'; getprop ro.hw.country; echo '@@'; getprop ro.boot.flash.locked; echo '@@'; getprop ro.boot.verifiedbootstate; echo '@@'; getprop ro.boot.vbmeta.device_state; echo '@@'; getprop ro.secureboot.lockstate; echo '@@'; dumpsys battery\"",
                        3500
                    );
                    string[] segs = (propsRaw ?? "").Split(new[] { "@@" }, StringSplitOptions.None);
                    string adbBrand = segs.Length > 0 ? segs[0].Trim() : "";
                    string adbMfr = segs.Length > 1 ? segs[1].Trim() : "";
                    string model = segs.Length > 2 ? segs[2].Trim() : "";
                    string device = segs.Length > 3 ? segs[3].Trim() : "";
                    string market = segs.Length > 4 ? segs[4].Trim() : "";
                    if (string.IsNullOrEmpty(market) && segs.Length > 5) market = segs[5].Trim();
                    if (string.IsNullOrEmpty(market) && segs.Length > 6) market = segs[6].Trim();
                    if (string.IsNullOrEmpty(market) && segs.Length > 7) market = segs[7].Trim();
                    if (string.IsNullOrEmpty(market) && segs.Length > 8) market = segs[8].Trim();

                    string buildId = segs.Length > 9 ? segs[9].Trim() : "";
                    if (string.IsNullOrEmpty(buildId) && segs.Length > 10) buildId = segs[10].Trim();
                    if (string.IsNullOrEmpty(buildId) && segs.Length > 11) buildId = segs[11].Trim();
                    if (string.IsNullOrEmpty(buildId) && segs.Length > 12) buildId = segs[12].Trim();

                    string detectedOem = IdentifyAdbBrand(adbBrand, adbMfr, model, market + " " + buildId);
                    if (!string.IsNullOrEmpty(detectedOem) && detectedOem != brand)
                    {
                        res["brandMismatch"] = true;
                        res["detectedBrand"] = detectedOem.ToUpperInvariant();
                        res["mismatchMsg"] = string.Format("Dang cam may {0} ({1}) qua ADB — vui long doi sang dung hang {0}!", detectedOem.ToUpperInvariant(), string.IsNullOrEmpty(market) ? model : market);
                        return res;
                    }

                    string rgn = segs.Length > 13 ? segs[13].Trim() : "";
                    if (string.IsNullOrEmpty(rgn) && segs.Length > 14) rgn = segs[14].Trim();
                    if (string.IsNullOrEmpty(rgn) && segs.Length > 15) rgn = segs[15].Trim();
                    if (string.IsNullOrEmpty(rgn) && brand == "honor" && !string.IsNullOrEmpty(buildId))
                    {
                        if (buildId.IndexOf("(C636", StringComparison.OrdinalIgnoreCase) >= 0) rgn = "SEA/C636";
                        else if (buildId.IndexOf("(C431", StringComparison.OrdinalIgnoreCase) >= 0) rgn = "EU/C431";
                        else if (buildId.IndexOf("(C00", StringComparison.OrdinalIgnoreCase) >= 0) rgn = "CN/C00";
                        else if (buildId.IndexOf("(C185", StringComparison.OrdinalIgnoreCase) >= 0) rgn = "MEA/C185";
                        else if (buildId.IndexOf("(C675", StringComparison.OrdinalIgnoreCase) >= 0) rgn = "IN/C675";
                    }

                    string flashLocked = segs.Length > 16 ? segs[16].Trim() : "";
                    string vbState = segs.Length > 17 ? segs[17].Trim() : "";
                    string vbmetaState = segs.Length > 18 ? segs[18].Trim() : "";
                    string secLock = segs.Length > 19 ? segs[19].Trim() : "";

                    bool? blUnlocked = ParseBootloaderFromProps(flashLocked, vbState, vbmetaState, secLock);

                    string batOut = segs.Length > 20 ? segs[20] : "";
                    Match mb = Regex.Match(batOut ?? "", @"level:\s*(\d+)", RegexOptions.IgnoreCase);
                    string bat = mb.Success ? (mb.Groups[1].Value + "%") : "\u2014";

                    Dictionary<string, object> st = ResolveOemStrategy(brand, "adb", blUnlocked);
                    res["connected"] = true;
                    res["connType"] = "adb";
                    res["adbReady"] = true;
                    res["serial"] = adbSerial;
                    res["detectedBrand"] = !string.IsNullOrEmpty(adbBrand) ? adbBrand : adbMfr;
                    res["model"] = string.IsNullOrEmpty(model) ? device : model;
                    res["codename"] = device;
                    res["commercialName"] = string.IsNullOrEmpty(market) ? (string.IsNullOrEmpty(model) ? brand.ToUpperInvariant() : model) : market;
                    res["currentBuild"] = buildId;
                    res["regionHint"] = rgn.ToUpperInvariant();
                    res["bootloaderUnlocked"] = blUnlocked;
                    res["bat"] = bat;
                    res["port"] = "ADB (" + adbSerial + ")";
                    res["mode"] = "Android ADB";
                    res["strategy"] = st;
                    return res;
                }
            }

            // 4. Check Emergency PnP Ports: Qualcomm 9008 / MTK BROM / Honor-Huawei USB COM 1.0
            try
            {
                using (ManagementObjectSearcher s = new ManagementObjectSearcher("SELECT Name, DeviceID FROM Win32_PnPEntity WHERE Status='OK' AND (Name LIKE '%9008%' OR DeviceID LIKE '%PID_9008%' OR Name LIKE '%MediaTek%' OR DeviceID LIKE '%VID_0E8D%' OR DeviceID LIKE '%VID_12D1&PID_3609%' OR Name LIKE '%USB COM 1.0%')"))
                {
                    foreach (ManagementObject mo in s.Get())
                    {
                        string name = Convert.ToString(mo["Name"] ?? "");
                        string devId = Convert.ToString(mo["DeviceID"] ?? "").ToUpperInvariant();
                        Match cm = Regex.Match(name, @"\(COM(\d+)\)");
                        string com = cm.Success ? ("COM" + cm.Groups[1].Value) : "USB";

                        if (devId.Contains("PID_3609") || name.IndexOf("USB COM 1.0", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            Dictionary<string, object> st = ResolveOemStrategy(brand, "huawei_com1", null);
                            res["connected"] = true;
                            res["connType"] = "huawei_com1";
                            res["commercialName"] = "Honor / Huawei USB COM 1.0";
                            res["port"] = com + " (USB COM 1.0)";
                            res["mode"] = "Testpoint COM 1.0";
                            res["edlAuthWarning"] = Convert.ToString(st["warning"]);
                            res["strategy"] = st;
                            return res;
                        }
                        if (devId.Contains("PID_9008") || name.IndexOf("9008", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            Dictionary<string, object> st = ResolveOemStrategy(brand, "edl9008", null);
                            res["connected"] = true;
                            res["connType"] = "edl9008";
                            res["commercialName"] = brand.ToUpperInvariant() + " Qualcomm EDL 9008";
                            res["port"] = com + " (QDLoader 9008)";
                            res["mode"] = "Qualcomm EDL 9008";
                            res["edlAuthWarning"] = Convert.ToString(st["warning"]);
                            res["strategy"] = st;
                            return res;
                        }
                        if (devId.Contains("VID_0E8D") && (devId.Contains("PID_0003") || devId.Contains("PID_2000") || name.IndexOf("PreLoader", StringComparison.OrdinalIgnoreCase) >= 0 || name.IndexOf("USB Port", StringComparison.OrdinalIgnoreCase) >= 0))
                        {
                            Dictionary<string, object> st = ResolveOemStrategy(brand, "mtk_brom", null);
                            res["connected"] = true;
                            res["connType"] = "mtk_brom";
                            res["commercialName"] = brand.ToUpperInvariant() + " MediaTek BROM / Preloader";
                            res["port"] = com + " (MTK BROM)";
                            res["mode"] = "MediaTek BROM";
                            res["edlAuthWarning"] = Convert.ToString(st["warning"]);
                            res["strategy"] = st;
                            return res;
                        }
                    }
                }
            }
            catch { }

            // 5. Check if a Samsung phone in Download Mode is plugged in -> auto-switch
            if (!res.ContainsKey("brandMismatch"))
            {
                string dlComSam = "", mdmSam = "";
                FindSamsungComPorts(out dlComSam, out mdmSam);
                if (!string.IsNullOrEmpty(dlComSam))
                {
                    res["brandMismatch"] = true;
                    res["detectedBrand"] = "SAMSUNG";
                    res["mismatchMsg"] = "Dang cam may SAMSUNG o Download Mode (" + dlComSam + ") — tu dong chuyen sang dung hang!";
                }
            }

            return res;
        }

        private Dictionary<string, object> CheckOemLocalFw(string brandRaw, string modelRaw, string versionRaw, string exactPath)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["downloading"] = false;
            res["downloadingName"] = "";
            if (!string.IsNullOrEmpty(exactPath))
            {
                bool exists = false;
                try
                {
                    if (File.Exists(exactPath))
                    {
                        FileInfo fi = new FileInfo(exactPath);
                        if (fi.Length > 0)
                        {
                            exists = true;
                            Dictionary<string, object> lf = new Dictionary<string, object>();
                            lf["path"] = fi.FullName;
                            lf["name"] = fi.Name;
                            lf["size"] = fi.Length;
                            lf["inspect"] = OemPackageInspector.Inspect(brandRaw, fi.FullName);
                            res["localFile"] = lf;
                        }
                    }
                }
                catch { }
                res["exactExists"] = exists;
                return res;
            }

            string brand = (brandRaw ?? "").Trim().ToLowerInvariant();
            string mUp = (modelRaw ?? "").Trim().ToUpperInvariant();
            string vUp = (versionRaw ?? "").Trim().ToUpperInvariant();
            string desk = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            string[] dirs = new[] { Path.Combine(_fwDir, brand), _fwDir, _downloadsDir, _customSaveDir, desk };

            FileInfo best = null;
            for (int di = 0; di < dirs.Length; di++)
            {
                string dir = dirs[di];
                if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir)) continue;
                try
                {
                    string[] files = Directory.GetFiles(dir, "*.*", SearchOption.TopDirectoryOnly);
                    for (int i = 0; i < files.Length; i++)
                    {
                        string fp = files[i];
                        string fn = Path.GetFileName(fp);
                        string up = fn.ToUpperInvariant();
                        if (!string.IsNullOrEmpty(mUp) && !up.Contains(mUp) && (string.IsNullOrEmpty(vUp) || !up.Contains(vUp))) continue;
                        if (up.EndsWith(".CRDOWNLOAD") || up.EndsWith(".PART") || up.EndsWith(".TMP"))
                        {
                            res["downloading"] = true;
                            res["downloadingName"] = fn;
                            continue;
                        }
                        if (!(up.EndsWith(".ZIP") || up.EndsWith(".OZIP") || up.EndsWith(".OFP") || up.EndsWith(".OPS") || up.EndsWith(".APP"))) continue;
                        FileInfo fi = new FileInfo(fp);
                        if (fi.Length > 100L * 1024L * 1024L)
                        {
                            if (best == null || fi.LastWriteTimeUtc > best.LastWriteTimeUtc) best = fi;
                        }
                    }
                }
                catch { }
            }

            if (best != null)
            {
                Dictionary<string, object> lf = new Dictionary<string, object>();
                lf["path"] = best.FullName;
                lf["name"] = best.Name;
                lf["size"] = best.Length;
                lf["inspect"] = OemPackageInspector.Inspect(brand, best.FullName);
                res["localFile"] = lf;
            }
            return res;
        }

        private Dictionary<string, object> CheckOemFw(string brandRaw, string modelRaw, string regionRaw, string exactPath)
        {
            return CheckOemFw(brandRaw, modelRaw, regionRaw, exactPath, "", "", false);
        }

        private Dictionary<string, object> CheckOemFw(string brandRaw, string modelRaw, string regionRaw, string exactPath, string otaVersion, string marketName, bool forceRefresh)
        {
            string brand = (brandRaw ?? "oppo").Trim().ToLowerInvariant();
            string model = (modelRaw ?? "").Trim().ToUpperInvariant();
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["brand"] = brand;
            res["model"] = model;
            res["portalUrl"] = GetOemPortalUrl(brand, model);
            res["removableDrives"] = (brand == "honor") ? EnumerateRemovableDrives().ToArray() : new object[0];
            res["regions"] = new object[0];
            res["selectedRegion"] = string.IsNullOrEmpty(regionRaw) ? "GLO" : regionRaw.Trim().ToUpperInvariant();

            List<Dictionary<string, object>> releases = null;
            if ((brand == "oppo" || brand == "realme") && !string.IsNullOrEmpty(model))
            {
                releases = _oplusCatalog.FindLatest(model, regionRaw, otaVersion, forceRefresh);
            }
            else if (brand == "vivo" && (!string.IsNullOrEmpty(model) || !string.IsNullOrEmpty(marketName)))
            {
                releases = _vivoCatalog.FindLatest(model, marketName, regionRaw, forceRefresh);
            }

            if (releases != null)
            {
                res["regions"] = releases.ToArray();
                if (releases.Count > 0)
                {
                    bool foundSel = false;
                    for (int i = 0; i < releases.Count; i++)
                    {
                        if (string.Equals(Convert.ToString(releases[i]["region"]), Convert.ToString(res["selectedRegion"]), StringComparison.OrdinalIgnoreCase))
                        {
                            foundSel = true;
                            break;
                        }
                    }
                    if (!foundSel) res["selectedRegion"] = Convert.ToString(releases[0]["region"]);
                }
            }

            Dictionary<string, object> loc = CheckOemLocalFw(brand, model, "", exactPath);
            if (loc.ContainsKey("localFile")) res["localFile"] = loc["localFile"];
            if (loc.ContainsKey("downloading")) res["downloading"] = loc["downloading"];
            if (loc.ContainsKey("downloadingName")) res["downloadingName"] = loc["downloadingName"];
            return res;
        }

        private Dictionary<string, object> PickOemFirmwareFile(string brand)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["cancelled"] = false;

            string selectedPath = "";
            Exception uiErr = null;
            ManualResetEvent done = new ManualResetEvent(false);

            Thread t = new Thread(delegate()
            {
                try
                {
                    using (Form owner = CreateForegroundDialogOwner())
                    using (OpenFileDialog dlg = new OpenFileDialog())
                    {
                        dlg.Title = "Chon goi ROM (" + (brand ?? "OEM").ToUpperInvariant() + ")";
                        dlg.Filter = "Firmware (.zip;.ozip;.app;.bat;.ofp;.ops)|*.zip;*.ozip;*.app;*.bat;*.ofp;*.ops|Tat ca file (*.*)|*.*";
                        dlg.InitialDirectory = (!string.IsNullOrEmpty(_customSaveDir) && Directory.Exists(_customSaveDir))
                            ? _customSaveDir
                            : (Directory.Exists(_downloadsDir) ? _downloadsDir : _fwDir);
                        dlg.Multiselect = false;
                        if (dlg.ShowDialog(owner) == DialogResult.OK) selectedPath = dlg.FileName;
                    }
                }
                catch (Exception ex) { uiErr = ex; }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            done.WaitOne(120000);

            if (uiErr != null) { res["error"] = uiErr.Message; return res; }
            if (string.IsNullOrEmpty(selectedPath)) { res["cancelled"] = true; return res; }
            FileInfo fi = new FileInfo(selectedPath);
            res["ok"] = true;
            res["path"] = fi.FullName;
            res["name"] = fi.Name;
            res["size"] = fi.Length;
            res["inspect"] = OemPackageInspector.Inspect(brand, fi.FullName);
            return res;
        }

        private Dictionary<string, object> StartOemDownload(Dictionary<string, object> body)
        {
            string url = GetStr(body, "url");
            string fileName = GetStr(body, "fileName");
            string savePath = GetStr(body, "savePath");
            string saveDir = GetStr(body, "saveDir");
            if (string.IsNullOrEmpty(url))
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false;
                err["error"] = "Thieu URL tai ROM.";
                return err;
            }
            lock (_oemDlLock)
            {
                if (_oemDl.running)
                {
                    Dictionary<string, object> busy = new Dictionary<string, object>();
                    busy["ok"] = true;
                    busy["alreadyRunning"] = true;
                    return busy;
                }
                string cleanName = string.IsNullOrEmpty(fileName) ? Path.GetFileName(new Uri(url).AbsolutePath) : fileName;
                if (string.IsNullOrEmpty(cleanName) || !cleanName.Contains(".")) cleanName = "ota_package.zip";
                string target = !string.IsNullOrEmpty(savePath) ? savePath : Path.Combine(string.IsNullOrEmpty(saveDir) ? _downloadsDir : saveDir, cleanName);
                _oemDl = new DownloadJobState();
                _oemDl.running = true;
                _oemDl.stage = "Dang ket noi may chu OTA...";
                _oemDl.fileName = Path.GetFileName(target);
                _oemDl.targetPath = target;
                _oemDl.fallbackUrl = url;
                _oemDl.updatedAtMs = NowUnixMs();
            }
            string finalTarget;
            lock (_oemDlLock) finalTarget = _oemDl.targetPath;
            Task.Run(delegate { ExecuteOemDownload(url, finalTarget); });
            Dictionary<string, object> ok = new Dictionary<string, object>();
            ok["ok"] = true;
            ok["targetPath"] = finalTarget;
            return ok;
        }

        private HttpWebRequest CreateOemDownloadRequest(string url, bool allowAutoRedirect)
        {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = "GET";
            req.Timeout = 30000;
            req.ReadWriteTimeout = 30000;
            req.AllowAutoRedirect = allowAutoRedirect;
            if (IsOplusCdnUrl(url))
            {
                req.UserAgent = "okhttp/3.12.12";
                req.Headers["userId"] = "oplus-ota|16002018";
                req.Accept = "*/*";
            }
            else
            {
                req.UserAgent = "Dalvik/2.1.0 (Linux; U; Android 14)";
            }
            return req;
        }

        private string ResolveOplusRedirectIfAny(string url)
        {
            if (!IsOplusCdnUrl(url)) return url;
            string current = url;
            for (int hop = 0; hop < 3; hop++)
            {
                HttpWebRequest headReq = (HttpWebRequest)WebRequest.Create(current);
                headReq.Method = "HEAD";
                headReq.AllowAutoRedirect = false;
                headReq.Timeout = 15000;
                headReq.ReadWriteTimeout = 15000;
                headReq.UserAgent = "okhttp/3.12.12";
                headReq.Headers["userId"] = "oplus-ota|16002018";
                headReq.Accept = "*/*";
                lock (_oemDlLock) _oemDl.activeReq = headReq;
                try
                {
                    using (HttpWebResponse resp = (HttpWebResponse)headReq.GetResponse())
                    {
                        int sc = (int)resp.StatusCode;
                        string loc = resp.Headers["Location"];
                        if (sc >= 300 && sc < 400 && !string.IsNullOrEmpty(loc))
                        {
                            current = new Uri(new Uri(current), loc).ToString();
                            continue;
                        }
                        if (IsInvalidFirmwareContentType(resp.ContentType))
                        {
                            throw new Exception("Link OTA OPlus tra ve " + resp.ContentType + " — khong phai file ROM.");
                        }
                        break;
                    }
                }
                catch (WebException wex)
                {
                    HttpWebResponse hr = wex.Response as HttpWebResponse;
                    if (hr != null)
                    {
                        int sc = (int)hr.StatusCode;
                        string loc = hr.Headers["Location"];
                        hr.Close();
                        if (sc >= 300 && sc < 400 && !string.IsNullOrEmpty(loc))
                        {
                            current = new Uri(new Uri(current), loc).ToString();
                            continue;
                        }
                    }
                    break;
                }
            }
            return current;
        }

        private void ExecuteOemDownload(string url, string targetPath)
        {
            string partPath = targetPath + ".part";
            try
            {
                string dir = Path.GetDirectoryName(targetPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);

                string finalUrl = ResolveOplusRedirectIfAny(url);
                lock (_oemDlLock) { if (_oemDl.aborted) throw new OperationCanceledException(); }
                HttpWebRequest req = CreateOemDownloadRequest(finalUrl, true);
                lock (_oemDlLock) _oemDl.activeReq = req;
                StreamHttpDownloadToDisk(req, _oemDlLock, _oemDl, "Dang tai Firmware OTA...", partPath, targetPath, 1048576L);

                FileInfo finalFi = new FileInfo(targetPath);
                lock (_oemDlLock)
                {
                    _oemDl.running = false;
                    _oemDl.done = true;
                    _oemDl.ok = true;
                    _oemDl.pct = 100;
                    _oemDl.pctExact = 100;
                    _oemDl.downloadedBytes = finalFi.Length;
                    _oemDl.totalBytes = finalFi.Length;
                    _oemDl.speed = "0 MB/s";
                    _oemDl.stage = "Da tai xong Firmware!";
                    _oemDl.updatedAtMs = NowUnixMs();
                    _oemDl.activeReq = null;
                }
            }
            catch (OperationCanceledException)
            {
                try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                lock (_oemDlLock)
                {
                    _oemDl.running = false; _oemDl.done = true; _oemDl.ok = false; _oemDl.aborted = true;
                    _oemDl.stage = "Da huy tai Firmware."; _oemDl.activeReq = null; _oemDl.updatedAtMs = NowUnixMs();
                }
            }
            catch (Exception ex)
            {
                try { if (File.Exists(partPath)) File.Delete(partPath); } catch { }
                lock (_oemDlLock)
                {
                    _oemDl.running = false; _oemDl.done = true; _oemDl.ok = false;
                    _oemDl.error = ex.Message; _oemDl.stage = "Loi tai: " + ex.Message;
                    _oemDl.activeReq = null; _oemDl.updatedAtMs = NowUnixMs();
                }
            }
        }

        private Dictionary<string, object> GetOemDownloadStatus()
        {
            lock (_oemDlLock)
            {
                Dictionary<string, object> r = new Dictionary<string, object>();
                r["running"] = _oemDl.running;
                r["done"] = _oemDl.done;
                r["ok"] = _oemDl.ok;
                r["aborted"] = _oemDl.aborted;
                r["pct"] = _oemDl.pct;
                r["pctExact"] = _oemDl.pctExact;
                r["speed"] = _oemDl.speed;
                r["stage"] = _oemDl.stage;
                r["fileName"] = _oemDl.fileName;
                r["targetPath"] = _oemDl.targetPath;
                r["downloadedBytes"] = _oemDl.downloadedBytes;
                r["totalBytes"] = _oemDl.totalBytes;
                r["error"] = _oemDl.error;
                r["updatedAtMs"] = _oemDl.updatedAtMs;
                return r;
            }
        }

        private Dictionary<string, object> AbortOemDownload()
        {
            lock (_oemDlLock)
            {
                _oemDl.aborted = true;
                if (_oemDl.activeReq != null) { try { _oemDl.activeReq.Abort(); } catch { } }
            }
            Dictionary<string, object> r = new Dictionary<string, object>();
            r["ok"] = true;
            return r;
        }

        private Dictionary<string, object> RunOemAction(string brand, string action)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            ToolPaths tp = LocateTools();
            Dictionary<string, object> cur = DetectOemDevice(brand);
            if (!Convert.ToBoolean(cur["connected"]))
            {
                res["ok"] = false; res["error"] = "Chua phat hien thiet bi qua USB."; return res;
            }
            string ser = Convert.ToString(cur["serial"] ?? "");
            string connType = Convert.ToString(cur["connType"] ?? "");

            if (action == "reboot-fastboot")
            {
                if (connType == "fastboot") { res["ok"] = true; return res; }
                if (string.IsNullOrEmpty(tp.adbPath)) { res["ok"] = false; res["error"] = "Chua co ADB."; return res; }
                RunCmd(tp.adbPath, (string.IsNullOrEmpty(ser) ? "" : ("-s " + ser + " ")) + "reboot bootloader", 4000);
                res["ok"] = true; return res;
            }
            if (action == "reboot-recovery")
            {
                if (connType == "fastboot" && !string.IsNullOrEmpty(tp.fastbootPath))
                {
                    RunCmdCombined(tp.fastbootPath, "-s " + ser + " reboot recovery", 4000);
                    res["ok"] = true; return res;
                }
                if (string.IsNullOrEmpty(tp.adbPath)) { res["ok"] = false; res["error"] = "Chua co ADB."; return res; }
                RunCmd(tp.adbPath, (string.IsNullOrEmpty(ser) ? "" : ("-s " + ser + " ")) + "reboot recovery", 4000);
                res["ok"] = true; return res;
            }
            if (action == "reboot-system")
            {
                if (connType == "fastboot" && !string.IsNullOrEmpty(tp.fastbootPath)) RunCmdCombined(tp.fastbootPath, "-s " + ser + " reboot", 4000);
                else if (!string.IsNullOrEmpty(tp.adbPath)) RunCmd(tp.adbPath, (string.IsNullOrEmpty(ser) ? "" : ("-s " + ser + " ")) + "reboot", 4000);
                res["ok"] = true; return res;
            }
            res["ok"] = false;
            res["error"] = "Lenh khong ho tro: " + action;
            return res;
        }

        private void AddOemFlashLog(string msg)
        {
            lock (_oemFlashLock)
            {
                _oemFlash.logs.Add(msg);
                if (_oemFlash.logs.Count > 250) _oemFlash.logs.RemoveAt(0);
            }
            LogLine("[OEM] " + msg);
        }

        private void SetOemFlashProgress(int stage, int part, double pctExact, string spd, string msg, string detail, long bytesDone, long bytesTotal)
        {
            if (pctExact < 0) pctExact = 0;
            if (pctExact > 100) pctExact = 100;
            lock (_oemFlashLock)
            {
                _oemFlash.stageIdx = stage;
                _oemFlash.partIdx = part;
                _oemFlash.pctExact = Math.Round(pctExact, 1);
                _oemFlash.pct = (int)Math.Round(pctExact);
                _oemFlash.speed = spd;
                _oemFlash.stageMsg = msg;
                _oemFlash.detail = detail ?? "";
                _oemFlash.bytesDone = bytesDone;
                _oemFlash.bytesTotal = bytesTotal;
                _oemFlash.updatedAtMs = NowUnixMs();
            }
        }

        private void FailOemFlash(string err)
        {
            lock (_oemFlashLock)
            {
                _oemFlash.running = false;
                _oemFlash.done = true;
                _oemFlash.pass = false;
                _oemFlash.error = err;
                _oemFlash.stageMsg = err;
                _oemFlash.finishedAtMs = NowUnixMs();
                _oemFlash.updatedAtMs = _oemFlash.finishedAtMs;
            }
            AddOemFlashLog("LOI: " + err);
        }

        private bool IsOemAborted()
        {
            lock (_oemFlashLock) return _oemFlash.aborted;
        }

        private Dictionary<string, object> StartOemFlash(Dictionary<string, object> body)
        {
            if (IsBackupBusy())
            {
                Dictionary<string, object> busyErr = new Dictionary<string, object>();
                busyErr["ok"] = false;
                busyErr["error"] = "Dang chay Sao luu / Khoi phuc du lieu — hay doi xong hoac bam Dung truoc khi nap ROM.";
                return busyErr;
            }
            string brand = GetStr(body, "brand").Trim().ToLowerInvariant();
            string localPath = GetStr(body, "localPath");
            string flashKind = GetStr(body, "flashKind").Trim().ToLowerInvariant();
            string dataMode = GetStr(body, "dataMode").Trim().ToLowerInvariant();
            string targetDrive = GetStr(body, "targetDrive").Trim();
            dataMode = (dataMode == "wipe") ? "wipe" : "keep";

            if (string.IsNullOrEmpty(localPath) || !File.Exists(localPath))
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false; err["error"] = "Chua chon file ROM hop le tren PC."; return err;
            }
            if (localPath.EndsWith(".ofp", StringComparison.OrdinalIgnoreCase) || localPath.EndsWith(".ops", StringComparison.OrdinalIgnoreCase))
            {
                Dictionary<string, object> err = new Dictionary<string, object>();
                err["ok"] = false; err["error"] = "Goi .ofp/.ops la Factory Auth ROM cho cong 9008/BROM — khong the nap mien phi qua ADB/Fastboot."; return err;
            }

            lock (_oemFlashLock)
            {
                if (_oemFlash.running)
                {
                    Dictionary<string, object> busy = new Dictionary<string, object>();
                    busy["ok"] = true; busy["alreadyRunning"] = true; return busy;
                }
                _oemFlash = new FlashJobState();
                _oemFlash.running = true;
                _oemFlash.model = GetStr(body, "model");
                _oemFlash.dataMode = dataMode;
                _oemFlash.stageMsg = "Dang khoi tao quy trinh " + brand.ToUpperInvariant() + "...";
                _oemFlash.startedAtMs = NowUnixMs();
                _oemFlash.updatedAtMs = _oemFlash.startedAtMs;
            }

            Task.Run(delegate {
                try
                {
                    if (flashKind == "dload_otg") ExecuteHonorDloadPipeline(localPath, targetDrive, dataMode);
                    else if (flashKind == "fastboot") ExecuteOemFastbootPipeline(brand, dataMode, localPath);
                    else if (flashKind == "ota_push") ExecuteOemAdbOtaPushPipeline(brand, dataMode, localPath);
                    else ExecuteOemSideloadPipeline(brand, dataMode, localPath);
                }
                catch (OperationCanceledException)
                {
                    FailOemFlash("Da dung theo yeu cau nguoi dung.");
                }
                catch (Exception ex)
                {
                    FailOemFlash(ex.Message);
                }
            });

            Dictionary<string, object> ok = new Dictionary<string, object>();
            ok["ok"] = true;
            return ok;
        }

        private void CopyStreamWithOemProgress(Stream input, Stream output, long knownTotal, ref long copiedSoFar, string label)
        {
            byte[] buf = new byte[262144];
            long winBytes = 0;
            DateTime winStart = DateTime.UtcNow;
            DateTime lastUi = DateTime.MinValue;
            string lastSpd = "0 MB/s";
            while (true)
            {
                if (IsOemAborted()) throw new OperationCanceledException();
                int nr = input.Read(buf, 0, buf.Length);
                if (nr <= 0) break;
                output.Write(buf, 0, nr);
                copiedSoFar += nr;
                winBytes += nr;
                DateTime now = DateTime.UtcNow;
                double ws = (now - winStart).TotalSeconds;
                if (ws >= 0.4)
                {
                    lastSpd = FirmwareZipExtractor.FormatSize((long)(winBytes / ws)) + "/s";
                    winStart = now; winBytes = 0;
                }
                if ((now - lastUi).TotalMilliseconds >= 100)
                {
                    lastUi = now;
                    double pct = knownTotal > 0 ? Math.Min(96.0, 10.0 + (copiedSoFar * 86.0 / knownTotal)) : 50.0;
                    SetOemFlashProgress(1, 2, pct, lastSpd, "Dang chep " + label + "...", FirmwareZipExtractor.FormatSize(copiedSoFar) + " / " + FirmwareZipExtractor.FormatSize(knownTotal), copiedSoFar, knownTotal);
                }
            }
        }

        private void ExecuteHonorDloadPipeline(string localPath, string targetDriveRaw, string dataMode)
        {
            SetOemFlashProgress(0, 0, 4, "0 MB/s", "Dang kiem tra chu ky Honor UPDATE.APP (55 AA 5A A5)...", Path.GetFileName(localPath), 0, 0);
            Dictionary<string, object> uRes = HonorUpdateAppInspector.InspectFile(localPath);
            if (!uRes.ContainsKey("valid") || !Convert.ToBoolean(uRes["valid"]))
            {
                throw new InvalidOperationException("File Honor khong hop le: " + Convert.ToString(uRes["error"] ?? "Khong tim thay UPDATE.APP."));
            }

            string driveRoot = targetDriveRaw;
            if (string.IsNullOrEmpty(driveRoot) || !Directory.Exists(driveRoot))
            {
                List<Dictionary<string, object>> rem = EnumerateRemovableDrives();
                if (rem.Count == 0) throw new InvalidOperationException("Chua thay USB OTG / The nho cam tren PC de chuan bi thu muc dload/.");
                driveRoot = Convert.ToString(rem[0]["root"]);
            }

            string dloadDir = Path.Combine(driveRoot, "dload");
            if (!Directory.Exists(dloadDir)) Directory.CreateDirectory(dloadDir);
            AddOemFlashLog("Da xac thuc UPDATE.APP -> Dang chuan bi thu muc " + dloadDir + "...");

            long copied = 0;
            if (localPath.EndsWith(".app", StringComparison.OrdinalIgnoreCase))
            {
                long tot = new FileInfo(localPath).Length;
                string dst = Path.Combine(dloadDir, "UPDATE.APP");
                using (FileStream fin = new FileStream(localPath, FileMode.Open, FileAccess.Read, FileShare.Read, 262144))
                using (FileStream fout = new FileStream(dst, FileMode.Create, FileAccess.Write, FileShare.None, 262144))
                {
                    CopyStreamWithOemProgress(fin, fout, tot, ref copied, "UPDATE.APP");
                }
            }
            else
            {
                using (ZipArchive za = ZipFile.OpenRead(localPath))
                {
                    List<ZipArchiveEntry> toExtract = new List<ZipArchiveEntry>();
                    long tot = 0;
                    for (int i = 0; i < za.Entries.Count; i++)
                    {
                        ZipArchiveEntry e = za.Entries[i];
                        if (string.IsNullOrEmpty(e.Name)) continue;
                        string lowN = e.Name.ToLowerInvariant();
                        if (lowN == "update.app" || lowN.EndsWith(".app") || (lowN.StartsWith("update_sd_") && lowN.EndsWith(".zip")))
                        {
                            toExtract.Add(e);
                            tot += e.Length;
                        }
                    }
                    if (toExtract.Count == 0) throw new InvalidOperationException("Khong tim thay UPDATE.APP trong file .zip.");
                    for (int i = 0; i < toExtract.Count; i++)
                    {
                        ZipArchiveEntry e = toExtract[i];
                        string outName = e.Name.Equals("UPDATE.APP", StringComparison.OrdinalIgnoreCase) ? "UPDATE.APP" : e.Name;
                        string dst = Path.Combine(dloadDir, outName);
                        using (Stream zin = e.Open())
                        using (FileStream fout = new FileStream(dst, FileMode.Create, FileAccess.Write, FileShare.None, 262144))
                        {
                            CopyStreamWithOemProgress(zin, fout, tot, ref copied, outName);
                        }
                    }
                }
            }

            SetOemFlashProgress(2, 3, 98, "0 MB/s", "Dang dong bo du lieu USB OTG...", dloadDir, copied, copied);
            Thread.Sleep(300);

            lock (_oemFlashLock)
            {
                _oemFlash.running = false; _oemFlash.done = true; _oemFlash.pass = true;
                _oemFlash.stageIdx = 3; _oemFlash.partIdx = 5; _oemFlash.pct = 100; _oemFlash.pctExact = 100;
                _oemFlash.speed = "0 MB/s";
                _oemFlash.stageMsg = "Da tao USB OTG dload thanh cong (" + dloadDir + ")!";
                _oemFlash.detail = dataMode == "wipe"
                    ? "Cam USB OTG vao may Honor -> Tat nguon -> Giu Vol + + Vol - + Nguon de nap. Neu nap xong van con du lieu cu, vao Recovery chon Wipe data / Factory reset."
                    : "Cam USB OTG vao may Honor -> Tat nguon -> Giu Vol + + Vol - + Nguon de nap. Luu y: nhieu goi dload Honor tu xoa trang theo ROM goc — dam bao da sao luu truoc khi chay.";
                _oemFlash.finishedAtMs = NowUnixMs();
                _oemFlash.updatedAtMs = _oemFlash.finishedAtMs;
            }
            AddOemFlashLog("PASS! Da chep chuan dload/UPDATE.APP ra " + dloadDir);
        }

        private void ExecuteOemSideloadPipeline(string brand, string dataMode, string localPath)
        {
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.adbPath)) throw new InvalidOperationException("Chua co adb.exe trong Bridge PC. Bam 'Cai ADB' truoc.");
            SetOemFlashProgress(0, 0, 4, "0 MB/s", "Dang kiem tra ket noi ADB / Sideload...", Path.GetFileName(localPath), 0, 0);

            Dictionary<string, object> cur = DetectOemDevice(brand);
            if (!Convert.ToBoolean(cur["connected"])) throw new InvalidOperationException("Chua thay thiet bi ket noi USB.");

            if (!Convert.ToBoolean(cur["inSideload"]))
            {
                if (!Convert.ToBoolean(cur["adbReady"]))
                {
                    throw new InvalidOperationException("Vui long dua may vao Recovery -> Apply update from ADB (Sideload) roi bam Bat dau.");
                }
                string ser = Convert.ToString(cur["serial"] ?? "");
                AddOemFlashLog("May dang o Android ADB — tu dong chuyen sang Recovery...");
                RunCmd(tp.adbPath, (string.IsNullOrEmpty(ser) ? "" : ("-s " + ser + " ")) + "reboot recovery", 4000);
                for (int w = 0; w < 60; w++)
                {
                    if (IsOemAborted()) throw new OperationCanceledException();
                    SetOemFlashProgress(0, 1, 8, "0 MB/s", "Dang cho may vao Recovery ADB Sideload... (" + (w + 1) + "/60s)", "Tren Recovery chon Apply update from ADB", 0, 0);
                    Thread.Sleep(1000);
                    cur = DetectOemDevice(brand);
                    if (Convert.ToBoolean(cur["inSideload"])) break;
                }
            }
            if (!Convert.ToBoolean(cur["inSideload"]))
            {
                throw new InvalidOperationException("Chua thay cong ADB Sideload. Tren dien thoai hay chon Recovery -> Install/Apply update from ADB.");
            }

            string sideSer = Convert.ToString(cur["serial"] ?? "");
            AddOemFlashLog("Bat dau adb sideload " + Path.GetFileName(localPath) + "...");
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = tp.adbPath;
            psi.Arguments = (string.IsNullOrEmpty(sideSer) ? "" : ("-s " + sideSer + " ")) + "sideload \"" + localPath + "\"";
            psi.UseShellExecute = false;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.CreateNoWindow = true;

            StringBuilder outBuf = new StringBuilder();
            int exitCode = -1;
            using (Process p = Process.Start(psi))
            {
                lock (_oemFlashLock) _oemFlash.activeProc = p;
                DataReceivedEventHandler onLine = delegate(object s, DataReceivedEventArgs e)
                {
                    if (string.IsNullOrWhiteSpace(e.Data)) return;
                    outBuf.AppendLine(e.Data);
                    Match mp = Regex.Match(e.Data, @"\(~(\d+)%\)");
                    if (mp.Success)
                    {
                        int pc;
                        if (int.TryParse(mp.Groups[1].Value, out pc))
                        {
                            double pNow = 10.0 + (Math.Min(100, pc) * 0.86);
                            SetOemFlashProgress(1, 2, pNow, "ADB USB", "Dang nap qua ADB Sideload (" + pc + "%)...", e.Data.Trim(), pc, 100);
                        }
                    }
                };
                p.OutputDataReceived += onLine;
                p.ErrorDataReceived += onLine;
                p.BeginOutputReadLine();
                p.BeginErrorReadLine();
                while (!p.WaitForExit(300))
                {
                    if (IsOemAborted()) { try { p.Kill(); } catch { } throw new OperationCanceledException(); }
                }
                p.WaitForExit();
                exitCode = p.ExitCode;
                lock (_oemFlashLock) _oemFlash.activeProc = null;
            }
            string combined = outBuf.ToString();
            if (exitCode != 0 && combined.IndexOf("Total xfer", StringComparison.OrdinalIgnoreCase) < 0)
            {
                throw new InvalidOperationException("ADB Sideload that bai: " + combined.Trim());
            }

            lock (_oemFlashLock)
            {
                _oemFlash.running = false; _oemFlash.done = true; _oemFlash.pass = true;
                _oemFlash.stageIdx = 3; _oemFlash.partIdx = 5; _oemFlash.pct = 100; _oemFlash.pctExact = 100;
                _oemFlash.speed = "0 MB/s";
                _oemFlash.stageMsg = dataMode == "wipe"
                    ? "Nap xong ROM — can bam Format data tren may"
                    : "Hoan tat ADB Sideload giu du lieu (PASS!)";
                _oemFlash.detail = dataMode == "wipe"
                    ? ("Do " + brand.ToUpperInvariant() + " khoa BL nen PC khong tu xoa duoc. Hay bam chon Wipe data / Format data ngay tren man hinh Recovery cua dien thoai de hoan tat chay trang, roi chon Reboot.")
                    : "Thiet bi dang cai dat goi ROM / khoi dong lai (giu nguyen du lieu).";
                _oemFlash.finishedAtMs = NowUnixMs();
                _oemFlash.updatedAtMs = _oemFlash.finishedAtMs;
            }
            AddOemFlashLog("PASS! ADB Sideload hoan tat.");
        }

        private void ExecuteOemAdbOtaPushPipeline(string brand, string dataMode, string localPath)
        {
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.adbPath)) throw new InvalidOperationException("Chua co adb.exe trong Bridge PC.");
            Dictionary<string, object> cur = DetectOemDevice(brand);
            if (!Convert.ToBoolean(cur["adbReady"])) throw new InvalidOperationException("Che do Day OTA yeu cau may dang bat Android + Go loi USB (ADB).");

            string adbSer = Convert.ToString(cur["serial"] ?? "");
            string dstName = Path.GetFileName(localPath);
            string remotePath = "/sdcard/" + dstName;
            long fSize = new FileInfo(localPath).Length;
            AddOemFlashLog("Dang day " + dstName + " (" + FirmwareZipExtractor.FormatSize(fSize) + ") vao " + remotePath + "...");

            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = tp.adbPath;
            psi.Arguments = "-s " + adbSer + " push \"" + localPath + "\" \"" + remotePath + "\"";
            psi.UseShellExecute = false;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.CreateNoWindow = true;

            StringBuilder outBuf = new StringBuilder();
            int exitCode = -1;
            using (Process p = Process.Start(psi))
            {
                lock (_oemFlashLock) _oemFlash.activeProc = p;
                DataReceivedEventHandler onLine = delegate(object s, DataReceivedEventArgs e)
                {
                    if (string.IsNullOrWhiteSpace(e.Data)) return;
                    outBuf.AppendLine(e.Data);
                    Match mp = Regex.Match(e.Data, @"\[\s*(\d+)%\]");
                    if (mp.Success)
                    {
                        int pc;
                        if (int.TryParse(mp.Groups[1].Value, out pc))
                        {
                            SetOemFlashProgress(1, 2, 5.0 + pc * 0.90, "ADB Push", "Dang chep ROM vao bo nho may (" + pc + "%)...", remotePath, pc, 100);
                        }
                    }
                };
                p.OutputDataReceived += onLine;
                p.ErrorDataReceived += onLine;
                p.BeginOutputReadLine();
                p.BeginErrorReadLine();
                while (!p.WaitForExit(300))
                {
                    if (IsOemAborted()) { try { p.Kill(); } catch { } throw new OperationCanceledException(); }
                }
                p.WaitForExit();
                exitCode = p.ExitCode;
                lock (_oemFlashLock) _oemFlash.activeProc = null;
            }
            if (exitCode != 0) throw new InvalidOperationException("ADB Push that bai: " + outBuf.ToString().Trim());

            lock (_oemFlashLock)
            {
                _oemFlash.running = false; _oemFlash.done = true; _oemFlash.pass = true;
                _oemFlash.stageIdx = 3; _oemFlash.partIdx = 5; _oemFlash.pct = 100; _oemFlash.pctExact = 100;
                _oemFlash.speed = "0 MB/s";
                _oemFlash.stageMsg = dataMode == "wipe"
                    ? "Da chep ROM — cai xong hay xoa sach tren may"
                    : "Da chep ROM vao /sdcard/ giu du lieu (PASS!)";
                _oemFlash.detail = dataMode == "wipe"
                    ? ("Buoc 1: Cai dat -> Cap nhat phan mem -> Cap nhat cuc bo -> chon " + dstName + ". Buoc 2: Sau khi cai xong, vao Dat lai goc (hoac Recovery -> Format data) de chay trang (khong xoa truoc khi cai).")
                    : ("Tren may: Cai dat -> Cap nhat phan mem -> Cap nhat cuc bo -> chon " + dstName);
                _oemFlash.finishedAtMs = NowUnixMs();
                _oemFlash.updatedAtMs = _oemFlash.finishedAtMs;
            }
            AddOemFlashLog("PASS! Da chep xong " + remotePath);
        }

        private string RunOemAbortableFastboot(string fbPath, string args, string workDir, int timeoutMs, out int exitCode)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = fbPath;
            psi.Arguments = args;
            if (!string.IsNullOrEmpty(workDir) && Directory.Exists(workDir)) psi.WorkingDirectory = workDir;
            psi.UseShellExecute = false;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.CreateNoWindow = true;
            using (Process proc = Process.Start(psi))
            {
                lock (_oemFlashLock) _oemFlash.activeProc = proc;
                Task<string> outTask = proc.StandardOutput.ReadToEndAsync();
                Task<string> errTask = proc.StandardError.ReadToEndAsync();
                DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
                while (!proc.WaitForExit(250))
                {
                    if (IsOemAborted())
                    {
                        try { proc.Kill(); } catch { }
                        lock (_oemFlashLock) _oemFlash.activeProc = null;
                        throw new OperationCanceledException();
                    }
                    if (DateTime.UtcNow > deadline)
                    {
                        try { proc.Kill(); } catch { }
                        lock (_oemFlashLock) _oemFlash.activeProc = null;
                        throw new TimeoutException("Fastboot qua thoi gian cho.");
                    }
                }
                proc.WaitForExit();
                exitCode = proc.ExitCode;
                lock (_oemFlashLock) _oemFlash.activeProc = null;
                string outT = "", errT = "";
                try { if (outTask.Wait(400)) outT = outTask.Result; } catch { }
                try { if (errTask.Wait(400)) errT = errTask.Result; } catch { }
                return (errT + " " + outT).Trim();
            }
        }

        private void ExecuteOemFastbootPipeline(string brand, string dataMode, string localPath)
        {
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.fastbootPath)) throw new InvalidOperationException("Chua co fastboot.exe trong Bridge PC.");
            SetOemFlashProgress(0, 0, 3, "0 MB/s", "Dang kiem tra trang thai Unlock Bootloader & Fastboot...", Path.GetFileName(localPath), 0, 0);

            Dictionary<string, object> cur = DetectOemDevice(brand);
            if (Convert.ToBoolean(cur["connected"]) && !Convert.ToBoolean(cur["inFastboot"]) && cur.ContainsKey("adbReady") && Convert.ToBoolean(cur["adbReady"]))
            {
                if (cur["bootloaderUnlocked"] != null && !Convert.ToBoolean(cur["bootloaderUnlocked"]))
                {
                    throw new InvalidOperationException("Bootloader dang KHOA! Khong the nap Fastboot.");
                }
                string adbSer = Convert.ToString(cur["serial"] ?? "");
                AddOemFlashLog("May dang o ADB — tu dong khoi dong sang Fastboot...");
                RunCmd(tp.adbPath, (string.IsNullOrEmpty(adbSer) ? "" : ("-s " + adbSer + " ")) + "reboot bootloader", 4000);
                for (int w = 0; w < 30; w++)
                {
                    if (IsOemAborted()) throw new OperationCanceledException();
                    SetOemFlashProgress(0, 0, 5, "0 MB/s", "Dang cho cong Fastboot USB (" + (w + 1) + "/30s)...", "", 0, 0);
                    Thread.Sleep(1000);
                    cur = DetectOemDevice(brand);
                    if (Convert.ToBoolean(cur["inFastboot"])) break;
                }
            }
            if (!Convert.ToBoolean(cur["connected"]) || !Convert.ToBoolean(cur["inFastboot"]))
            {
                throw new InvalidOperationException("Chua thay may o che do Fastboot USB.");
            }
            if (cur["bootloaderUnlocked"] == null || !Convert.ToBoolean(cur["bootloaderUnlocked"]))
            {
                throw new InvalidOperationException("Bootloader dang KHOA hoac chua xac nhan mo khoa! Khong the nap Fastboot.");
            }
            string fbSer = Convert.ToString(cur["serial"] ?? "");

            string workRoot = localPath.EndsWith(".bat", StringComparison.OrdinalIgnoreCase)
                ? (Path.GetDirectoryName(localPath) ?? "")
                : Path.Combine(_workDir, "oem_" + brand + "_" + Path.GetFileNameWithoutExtension(localPath));

            if (localPath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
            {
                Dictionary<string, object> ins = OemPackageInspector.Inspect(brand, localPath);
                string kind = Convert.ToString(ins["kind"] ?? "");
                if (kind == "ota_sideload" || kind == "honor_dload")
                {
                    throw new InvalidOperationException("Goi ROM nay la " + Convert.ToString(ins["label"]) + " — hay chuyen sang che do Sideload / OTA Push / dload.");
                }
                if (kind == "fastboot_update")
                {
                    AddOemFlashLog("Chay fastboot update " + Path.GetFileName(localPath) + "...");
                    SetOemFlashProgress(2, 3, 25, "Fastboot", "Dang nap goi Fastboot update...", Path.GetFileName(localPath), 0, 0);
                    string uArgs = "-s " + fbSer + (dataMode == "wipe" ? " -w " : " ") + "update \"" + localPath + "\"";
                    int uCode;
                    string uOut = RunOemAbortableFastboot(tp.fastbootPath, uArgs, "", 900000, out uCode);
                    if (uCode != 0 || uOut.IndexOf("FAILED", StringComparison.OrdinalIgnoreCase) >= 0) throw new InvalidOperationException("Fastboot update loi: " + uOut);
                    AddOemFlashLog("PASS! Fastboot update hoan tat.");
                    lock (_oemFlashLock)
                    {
                        _oemFlash.running = false; _oemFlash.done = true; _oemFlash.pass = true;
                        _oemFlash.stageIdx = 3; _oemFlash.partIdx = 5; _oemFlash.pct = 100; _oemFlash.pctExact = 100;
                        _oemFlash.speed = "0 MB/s"; _oemFlash.stageMsg = "Hoan tat nap Fastboot (PASS!)";
                        _oemFlash.detail = dataMode == "wipe"
                            ? "Da chay trang (-w) va nap Fastboot update — thiet bi dang khoi dong lai."
                            : "Da nap Fastboot update (giu du lieu) — thiet bi dang khoi dong lai.";
                        _oemFlash.finishedAtMs = NowUnixMs(); _oemFlash.updatedAtMs = _oemFlash.finishedAtMs;
                    }
                    return;
                }
                if (Directory.Exists(workRoot)) { try { Directory.Delete(workRoot, true); } catch { } }
                Directory.CreateDirectory(workRoot);
                SetOemFlashProgress(1, 0, 12, "Fastboot", "Dang giai nen goi Fastboot .zip...", Path.GetFileName(localPath), 0, 0);
                ZipFile.ExtractToDirectory(localPath, workRoot);
            }

            string batPath = XiaomiFastbootScriptParser.ResolveScriptPath(localPath, workRoot, dataMode);
            if (!string.IsNullOrEmpty(batPath))
            {
                XiaomiFastbootPlan plan = XiaomiFastbootScriptParser.Parse(batPath, dataMode, false);
                if (dataMode == "wipe" && !plan.HasWipeCommand)
                {
                    throw new InvalidOperationException("Kich ban .bat khong chua lenh xoa du lieu de chay trang. Hay chon flash_all.bat!");
                }
                if (plan.Steps.Count == 0) throw new InvalidOperationException("Kich ban .bat khong co lenh fastboot hop le.");
                for (int i = 0; i < plan.Steps.Count; i++)
                {
                    if (IsOemAborted()) throw new OperationCanceledException();
                    XiaomiFastbootStep stp = plan.Steps[i];
                    double p = 25.0 + ((double)i * 72.0 / plan.Steps.Count);
                    SetOemFlashProgress(2, 3, p, "Fastboot", "Dang chay (" + (i + 1) + "/" + plan.Steps.Count + "): " + stp.DisplayLabel, Path.GetFileName(batPath), i, plan.Steps.Count);
                    ProcessStartInfo psi = new ProcessStartInfo();
                    psi.FileName = tp.fastbootPath;
                    psi.Arguments = "-s " + fbSer + " " + stp.RawArgs;
                    psi.WorkingDirectory = plan.BatDir;
                    psi.UseShellExecute = false;
                    psi.RedirectStandardOutput = true;
                    psi.RedirectStandardError = true;
                    psi.CreateNoWindow = true;
                    using (Process proc = Process.Start(psi))
                    {
                        lock (_oemFlashLock) _oemFlash.activeProc = proc;
                        Task<string> outTask = proc.StandardOutput.ReadToEndAsync();
                        Task<string> errTask = proc.StandardError.ReadToEndAsync();
                        while (!proc.WaitForExit(250))
                        {
                            if (IsOemAborted()) { try { proc.Kill(); } catch { } throw new OperationCanceledException(); }
                        }
                        proc.WaitForExit();
                        lock (_oemFlashLock) _oemFlash.activeProc = null;
                        string outT = "";
                        string errT = "";
                        try { if (outTask.Wait(400)) outT = outTask.Result; } catch { }
                        try { if (errTask.Wait(400)) errT = errTask.Result; } catch { }
                        if (proc.ExitCode != 0 && !stp.IsReboot) throw new InvalidOperationException("Fastboot loi o " + stp.DisplayLabel + ": " + (errT + " " + outT).Trim());
                    }
                }
            }
            else
            {
                string[] imgs = Directory.GetFiles(workRoot, "*.img", SearchOption.AllDirectories);
                if (imgs.Length == 0) throw new InvalidOperationException("Khong tim thay file .img hay kich ban .bat trong goi ROM.");
                for (int i = 0; i < imgs.Length; i++)
                {
                    if (IsOemAborted()) throw new OperationCanceledException();
                    string imgPath = imgs[i];
                    string part = Path.GetFileNameWithoutExtension(imgPath).ToLowerInvariant();
                    if (dataMode == "keep" && (part == "userdata" || part == "metadata")) continue;
                    double p = 25.0 + ((double)i * 70.0 / imgs.Length);
                    SetOemFlashProgress(2, 3, p, "Fastboot", "Dang nap " + part + " (" + (i + 1) + "/" + imgs.Length + ")...", Path.GetFileName(imgPath), i, imgs.Length);
                    int rCode;
                    string rOut = RunOemAbortableFastboot(tp.fastbootPath, "-s " + fbSer + " flash " + part + " \"" + imgPath + "\"", "", 600000, out rCode);
                    if (rCode != 0 || rOut.IndexOf("FAILED", StringComparison.OrdinalIgnoreCase) >= 0) throw new InvalidOperationException("Fastboot flash " + part + " loi: " + rOut);
                }
                if (dataMode == "wipe")
                {
                    int wCode;
                    string wOut = RunOemAbortableFastboot(tp.fastbootPath, "-s " + fbSer + " -w", "", 120000, out wCode);
                    if (wCode != 0 || wOut.IndexOf("FAILED", StringComparison.OrdinalIgnoreCase) >= 0)
                    {
                        throw new InvalidOperationException("Da nap ROM nhung lenh xoa sach (fastboot -w) that bai: " + wOut);
                    }
                }
                RunCmdCombined(tp.fastbootPath, "-s " + fbSer + " reboot", 15000);
            }

            lock (_oemFlashLock)
            {
                _oemFlash.running = false; _oemFlash.done = true; _oemFlash.pass = true;
                _oemFlash.stageIdx = 3; _oemFlash.partIdx = 5; _oemFlash.pct = 100; _oemFlash.pctExact = 100;
                _oemFlash.speed = "0 MB/s";
                _oemFlash.stageMsg = "Hoan tat nap Fastboot (PASS!)";
                _oemFlash.detail = dataMode == "wipe"
                    ? "Da chay trang va nap xong Fastboot — thiet bi dang tu khoi dong lai."
                    : "Da nap Fastboot giu du lieu — thiet bi dang tu khoi dong lai.";
                _oemFlash.finishedAtMs = NowUnixMs();
                _oemFlash.updatedAtMs = _oemFlash.finishedAtMs;
            }
            AddOemFlashLog("PASS! Da nap xong Fastboot.");
        }

        private Dictionary<string, object> GetOemFlashStatus()
        {
            lock (_oemFlashLock)
            {
                Dictionary<string, object> res = new Dictionary<string, object>();
                res["running"] = _oemFlash.running;
                res["done"] = _oemFlash.done;
                res["pass"] = _oemFlash.pass;
                res["aborted"] = _oemFlash.aborted;
                res["model"] = _oemFlash.model;
                res["dataMode"] = _oemFlash.dataMode;
                res["stageIdx"] = _oemFlash.stageIdx;
                res["partIdx"] = _oemFlash.partIdx;
                res["pct"] = _oemFlash.pct;
                res["pctExact"] = _oemFlash.pctExact;
                res["speed"] = _oemFlash.speed;
                res["stageMsg"] = _oemFlash.stageMsg;
                res["detail"] = _oemFlash.detail;
                res["error"] = _oemFlash.error;
                res["bytesDone"] = _oemFlash.bytesDone;
                res["bytesTotal"] = _oemFlash.bytesTotal;
                res["startedAtMs"] = _oemFlash.startedAtMs;
                res["finishedAtMs"] = _oemFlash.finishedAtMs;
                res["updatedAtMs"] = _oemFlash.updatedAtMs;
                res["logs"] = _oemFlash.logs.ToArray();
                return res;
            }
        }

        private Dictionary<string, object> AbortOemFlash()
        {
            lock (_oemFlashLock)
            {
                _oemFlash.aborted = true;
                if (_oemFlash.activeProc != null) { try { _oemFlash.activeProc.Kill(); } catch { } }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        private Dictionary<string, object> ClearOemFlashState()
        {
            bool cleared = false;
            lock (_oemFlashLock)
            {
                if (!_oemFlash.running)
                {
                    _oemFlash = new FlashJobState();
                    cleared = true;
                }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["cleared"] = cleared;
            return res;
        }

        // ==================== SAO LUU & KHOI PHUC DU LIEU MAY KHACH (ANDROID + IPHONE) ====================
        private void InitBackupConfig(string localApp)
        {
            _backupConfigPath = string.IsNullOrEmpty(localApp)
                ? Path.Combine(_baseDir, "backup-config.json")
                : Path.Combine(localApp, @"TT-Mobile-Bridge\backup-config.json");

            string defaultRoot = "";
            try
            {
                if (Directory.Exists(@"D:\"))
                {
                    DriveInfo di = new DriveInfo("D");
                    if (di.IsReady && di.DriveType == DriveType.Fixed)
                    {
                        defaultRoot = @"D:\TT-Mobile-Backups";
                    }
                }
            }
            catch { }
            if (string.IsNullOrEmpty(defaultRoot))
            {
                string docs = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
                if (string.IsNullOrEmpty(docs))
                {
                    string prof = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                    docs = string.IsNullOrEmpty(prof) ? _baseDir : prof;
                }
                defaultRoot = Path.Combine(docs, "TT-Mobile-Backups");
            }
            _backupRootDir = defaultRoot;
            _backupRetentionDays = 14;

            try
            {
                if (File.Exists(_backupConfigPath))
                {
                    string raw = File.ReadAllText(_backupConfigPath, Encoding.UTF8);
                    Dictionary<string, object> cfg = _json.DeserializeObject(raw) as Dictionary<string, object>;
                    if (cfg != null)
                    {
                        string rd = GetStr(cfg, "rootDir").Trim();
                        if (!string.IsNullOrEmpty(rd) && Path.IsPathRooted(rd))
                        {
                            _backupRootDir = Path.GetFullPath(rd);
                        }
                        int days = (int)GetLong(cfg, "retentionDays", 14);
                        if (days >= 1 && days <= 365) _backupRetentionDays = days;
                    }
                }
            }
            catch { }
        }

        private void PersistBackupConfig()
        {
            try
            {
                string dir = Path.GetDirectoryName(_backupConfigPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                Dictionary<string, object> cfg = new Dictionary<string, object>();
                cfg["rootDir"] = _backupRootDir;
                cfg["retentionDays"] = _backupRetentionDays;
                File.WriteAllText(_backupConfigPath, _json.Serialize(cfg), new UTF8Encoding(false));
            }
            catch { }
        }

        private bool IsBackupBusy()
        {
            lock (_backupLock) { return _backup.running; }
        }

        private string FindIosBinary(string fileName)
        {
            string[] dirs = new[] {
                Path.Combine(_sharedToolsDir, "ios"),
                Path.Combine(_toolsDir, "ios"),
                Path.Combine(_baseDir, "ios"),
                _sharedToolsDir,
                _toolsDir
            };
            for (int i = 0; i < dirs.Length; i++)
            {
                try
                {
                    string p = Path.Combine(dirs[i], fileName);
                    if (File.Exists(p)) return p;
                }
                catch { }
            }
            return FindBinary(fileName);
        }

        private long GetLong(Dictionary<string, object> d, string key, long defVal)
        {
            if (d == null) return defVal;
            object v;
            if (!d.TryGetValue(key, out v) || v == null) return defVal;
            try { return Convert.ToInt64(v); } catch { return defVal; }
        }

        private List<string> GetStrList(Dictionary<string, object> d, string key)
        {
            List<string> list = new List<string>();
            if (d == null) return list;
            object v;
            if (!d.TryGetValue(key, out v) || v == null) return list;
            System.Collections.IList arr = v as System.Collections.IList;
            if (arr != null)
            {
                for (int i = 0; i < arr.Count; i++)
                {
                    string s = arr[i] != null ? Convert.ToString(arr[i]).Trim() : "";
                    if (!string.IsNullOrEmpty(s)) list.Add(s);
                }
            }
            return list;
        }

        private void GetDriveSpace(string dirPath, out long freeBytes, out long totalBytes)
        {
            freeBytes = 0;
            totalBytes = 0;
            try
            {
                string full = Path.GetFullPath(dirPath);
                string root = Path.GetPathRoot(full);
                if (!string.IsNullOrEmpty(root))
                {
                    DriveInfo di = new DriveInfo(root);
                    if (di.IsReady)
                    {
                        freeBytes = di.AvailableFreeSpace;
                        totalBytes = di.TotalSize;
                    }
                }
            }
            catch { }
        }

        private void ComputeDirStats(string rootDir, out long totalBytes, out int fileCount)
        {
            totalBytes = 0;
            fileCount = 0;
            if (string.IsNullOrEmpty(rootDir) || !Directory.Exists(rootDir)) return;
            Stack<string> stack = new Stack<string>();
            stack.Push(rootDir);
            while (stack.Count > 0)
            {
                string cur = stack.Pop();
                try
                {
                    string[] files = Directory.GetFiles(cur);
                    for (int i = 0; i < files.Length; i++)
                    {
                        try
                        {
                            FileInfo fi = new FileInfo(files[i]);
                            totalBytes += fi.Length;
                            fileCount++;
                        }
                        catch { }
                    }
                }
                catch { }
                try
                {
                    string[] dirs = Directory.GetDirectories(cur);
                    for (int i = 0; i < dirs.Length; i++) stack.Push(dirs[i]);
                }
                catch { }
            }
        }

        private string SanitizeAsciiSlug(string input, int maxLen)
        {
            string s = (input ?? "").Trim();
            if (string.IsNullOrEmpty(s)) return "";
            s = s.Replace('\u0111', 'd').Replace('\u0110', 'D');
            string norm = s.Normalize(NormalizationForm.FormD);
            StringBuilder clean = new StringBuilder();
            bool prevUnderscore = false;
            for (int i = 0; i < norm.Length; i++)
            {
                char c = norm[i];
                if (CharUnicodeInfo.GetUnicodeCategory(c) == UnicodeCategory.NonSpacingMark) continue;
                if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-')
                {
                    clean.Append(c);
                    prevUnderscore = false;
                }
                else
                {
                    if (!prevUnderscore && clean.Length > 0)
                    {
                        clean.Append('_');
                        prevUnderscore = true;
                    }
                }
                if (clean.Length >= maxLen) break;
            }
            string res = clean.ToString().Trim('_');
            return res;
        }

        private string ResolveSafeBackupDir(string backupId, out string err)
        {
            err = "";
            string id = (backupId ?? "").Trim();
            if (string.IsNullOrEmpty(id))
            {
                err = "Thieu ma thu muc sao luu (backupId).";
                return "";
            }
            if (id.IndexOf("..", StringComparison.Ordinal) >= 0 || id.IndexOf('/') >= 0 || id.IndexOf('\\') >= 0 || id.IndexOf(':') >= 0)
            {
                err = "Ma thu muc sao luu khong hop le.";
                return "";
            }
            try
            {
                string rootFull = Path.GetFullPath(_backupRootDir);
                if (!rootFull.EndsWith("\\", StringComparison.Ordinal)) rootFull += "\\";
                string candidate = Path.GetFullPath(Path.Combine(rootFull, id));
                if (!candidate.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase))
                {
                    err = "Duong dan khong nam trong thu muc sao luu.";
                    return "";
                }
                if (!Directory.Exists(candidate))
                {
                    err = "Khong tim thay thu muc sao luu: " + id;
                    return "";
                }
                return candidate;
            }
            catch (Exception ex)
            {
                err = "Loi kiem tra thu muc sao luu: " + ex.Message;
                return "";
            }
        }

        private string RunCmdInDir(string exePath, string args, int timeoutMs)
        {
            int dummy;
            string err;
            return RunCmdInDirEx(exePath, args, timeoutMs, out dummy, out err);
        }

        private string RunCmdInDirEx(string exePath, string args, int timeoutMs, out int exitCode, out string stderr)
        {
            exitCode = -1;
            stderr = "";
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = exePath;
                psi.Arguments = args;
                psi.WorkingDirectory = Path.GetDirectoryName(exePath) ?? _toolsDir;
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.CreateNoWindow = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                psi.StandardErrorEncoding = Encoding.UTF8;
                using (Process p = Process.Start(psi))
                {
                    Task<string> outTask = p.StandardOutput.ReadToEndAsync();
                    Task<string> errTask = p.StandardError.ReadToEndAsync();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                    }
                    else
                    {
                        exitCode = p.ExitCode;
                    }
                    string outTxt = "";
                    try { if (errTask.Wait(350)) stderr = (errTask.Result ?? "").Trim(); } catch { }
                    try { if (outTask.Wait(350)) outTxt = outTask.Result ?? ""; } catch { }
                    return outTxt;
                }
            }
            catch (Exception ex)
            {
                stderr = ex.Message;
                return "";
            }
        }

        private void KillBackupProcessTree(Process proc)
        {
            if (proc == null) return;
            int pid = 0;
            try { pid = proc.Id; } catch { pid = 0; }
            if (pid > 0)
            {
                try
                {
                    ProcessStartInfo tk = new ProcessStartInfo("taskkill", "/PID " + pid + " /T /F");
                    tk.UseShellExecute = false;
                    tk.CreateNoWindow = true;
                    using (Process tp = Process.Start(tk))
                    {
                        if (tp != null) tp.WaitForExit(2000);
                    }
                }
                catch { }
            }
            try { proc.Kill(); } catch { }
        }

        private bool IsBackupAborted()
        {
            lock (_backupLock) { return _backup.aborted; }
        }

        private void AddBackupLog(string line)
        {
            lock (_backupLock)
            {
                if (_backup.logs.Count > 240) _backup.logs.RemoveAt(0);
                _backup.logs.Add(line);
                _backup.updatedAtMs = NowUnixMs();
            }
        }

        private bool IsAdbDeviceOnline(string adbPath, string serial)
        {
            if (string.IsNullOrEmpty(adbPath) || string.IsNullOrEmpty(serial)) return false;
            try
            {
                string st = RunCmd(adbPath, "-s \"" + serial.Trim() + "\" get-state", 3000);
                return string.Equals((st ?? "").Trim(), "device", StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        private void SetBackupProgress(double pctExact, string stageMsg, string detail, long bytesDone, long bytesTotal, string speed)
        {
            lock (_backupLock)
            {
                if (pctExact >= 0.0)
                {
                    double clamp = Math.Max(0.0, Math.Min(100.0, pctExact));
                    _backup.pctExact = clamp;
                    _backup.pct = (int)Math.Round(clamp);
                }
                if (!string.IsNullOrEmpty(stageMsg)) _backup.stageMsg = stageMsg;
                if (detail != null) _backup.detail = detail;
                if (bytesDone >= 0) _backup.bytesDone = bytesDone;
                if (bytesTotal >= 0) _backup.bytesTotal = bytesTotal;
                if (!string.IsNullOrEmpty(speed)) _backup.speed = speed;
                _backup.updatedAtMs = NowUnixMs();
            }
        }

        private Dictionary<string, object> GetBackupConfig()
        {
            long freeBytes, totalBytes;
            GetDriveSpace(_backupRootDir, out freeBytes, out totalBytes);
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["rootDir"] = _backupRootDir;
            res["retentionDays"] = _backupRetentionDays;
            res["driveFreeBytes"] = freeBytes;
            res["driveTotalBytes"] = totalBytes;
            return res;
        }

        private Dictionary<string, object> SaveBackupConfig(Dictionary<string, object> body)
        {
            string rawRoot = GetStr(body, "rootDir").Trim();
            if (!string.IsNullOrEmpty(rawRoot))
            {
                if (!Path.IsPathRooted(rawRoot))
                {
                    Dictionary<string, object> err = new Dictionary<string, object>();
                    err["ok"] = false;
                    err["error"] = "Duong dan thu muc sao luu phai la duong dan day du (vi du D:\\TT-Mobile-Backups).";
                    return err;
                }
                string full = Path.GetFullPath(rawRoot);
                try { if (!Directory.Exists(full)) Directory.CreateDirectory(full); }
                catch (Exception ex)
                {
                    Dictionary<string, object> err = new Dictionary<string, object>();
                    err["ok"] = false;
                    err["error"] = "Khong tao duoc thu muc luu: " + ex.Message;
                    return err;
                }
                _backupRootDir = full;
            }
            if (body != null && body.ContainsKey("retentionDays"))
            {
                int days = (int)GetLong(body, "retentionDays", _backupRetentionDays);
                if (days < 1) days = 1;
                if (days > 365) days = 365;
                _backupRetentionDays = days;
            }
            PersistBackupConfig();
            return GetBackupConfig();
        }

        private Dictionary<string, object> PickBackupRootFolder()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = false;
            res["cancelled"] = false;

            string chosen = "";
            Exception uiErr = null;
            ManualResetEvent done = new ManualResetEvent(false);

            Thread t = new Thread(delegate()
            {
                try
                {
                    using (Form owner = CreateForegroundDialogOwner())
                    using (FolderBrowserDialog dlg = new FolderBrowserDialog())
                    {
                        dlg.Description = "Chon thu muc luu tru ban sao luu dien thoai khach hang";
                        if (Directory.Exists(_backupRootDir)) dlg.SelectedPath = _backupRootDir;
                        dlg.ShowNewFolderButton = true;
                        if (dlg.ShowDialog(owner) == DialogResult.OK)
                        {
                            chosen = dlg.SelectedPath;
                        }
                    }
                }
                catch (Exception ex) { uiErr = ex; }
                finally { done.Set(); }
            });
            t.SetApartmentState(ApartmentState.STA);
            t.Start();
            done.WaitOne(120000);

            if (uiErr != null)
            {
                res["error"] = uiErr.Message;
                return res;
            }
            if (string.IsNullOrEmpty(chosen))
            {
                res["cancelled"] = true;
                return res;
            }
            Dictionary<string, object> upd = new Dictionary<string, object>();
            upd["rootDir"] = chosen;
            return SaveBackupConfig(upd);
        }

        private Dictionary<string, object> StartSetupIosTools()
        {
            lock (_iosSetupLock)
            {
                if (_iosSetupRunning)
                {
                    Dictionary<string, object> b = new Dictionary<string, object>();
                    b["ok"] = true;
                    b["status"] = _iosSetupStatus;
                    b["message"] = _iosSetupMsg;
                    return b;
                }
                _iosSetupRunning = true;
                _iosSetupStatus = "downloading";
                _iosSetupMsg = "Dang tai bo cong cu iPhone (libimobiledevice)...";
            }

            Task.Run(delegate()
            {
                string tmpZip = Path.Combine(_sharedToolsDir, "ios-tools-" + DateTime.UtcNow.Ticks + ".zip");
                string tmpExtract = Path.Combine(_sharedToolsDir, "ios-tmp-" + DateTime.UtcNow.Ticks);
                string finalDir = Path.Combine(_sharedToolsDir, "ios");
                try
                {
                    if (!Directory.Exists(_sharedToolsDir)) Directory.CreateDirectory(_sharedToolsDir);
                    using (WebClient wc = new WebClient())
                    {
                        wc.Headers["User-Agent"] = "TT-Mobile-Bridge/" + BRIDGE_VERSION;
                        wc.DownloadFile(IOS_TOOLS_URL, tmpZip);
                    }
                    lock (_iosSetupLock)
                    {
                        _iosSetupStatus = "verifying";
                        _iosSetupMsg = "Dang kiem tra chu ky SHA-256...";
                    }
                    string actualSha = ComputeSha256Hex(tmpZip);
                    if (!string.Equals(actualSha, IOS_TOOLS_SHA256, StringComparison.OrdinalIgnoreCase))
                    {
                        throw new InvalidOperationException("SHA-256 bo cong cu iOS khong khop (" + actualSha + ").");
                    }
                    lock (_iosSetupLock)
                    {
                        _iosSetupStatus = "extracting";
                        _iosSetupMsg = "Dang giai nen bo cong cu iPhone...";
                    }
                    if (Directory.Exists(tmpExtract)) Directory.Delete(tmpExtract, true);
                    ZipFile.ExtractToDirectory(tmpZip, tmpExtract);
                    if (!File.Exists(Path.Combine(tmpExtract, "idevicebackup2.exe")))
                    {
                        throw new InvalidOperationException("Goi tai ve thieu idevicebackup2.exe.");
                    }
                    string oldBak = Path.Combine(_sharedToolsDir, "ios-old-" + DateTime.UtcNow.Ticks);
                    if (Directory.Exists(finalDir)) Directory.Move(finalDir, oldBak);
                    Directory.Move(tmpExtract, finalDir);
                    try { if (Directory.Exists(oldBak)) Directory.Delete(oldBak, true); } catch { }

                    lock (_iosSetupLock)
                    {
                        _iosSetupStatus = "ready";
                        _iosSetupMsg = "Da cai xong bo cong cu iPhone!";
                    }
                    LogLine("[OK] Da cai dat bo cong cu iPhone (libimobiledevice) vao: " + finalDir);
                }
                catch (Exception ex)
                {
                    lock (_iosSetupLock)
                    {
                        _iosSetupStatus = "error:" + ex.Message;
                        _iosSetupMsg = ex.Message;
                    }
                    LogLine("[ERR] Setup iOS tools failed: " + ex.Message);
                }
                finally
                {
                    try { if (File.Exists(tmpZip)) File.Delete(tmpZip); } catch { }
                    try { if (Directory.Exists(tmpExtract)) Directory.Delete(tmpExtract, true); } catch { }
                    lock (_iosSetupLock) { _iosSetupRunning = false; }
                }
            });

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["status"] = "downloading";
            return res;
        }

        private Dictionary<string, object> StartInstallAppleDriver()
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            string wingetPath = FindBinary("winget.exe");
            bool hasWinget = !string.IsNullOrEmpty(wingetPath) && File.Exists(wingetPath);
            if (hasWinget)
            {
                Task.Run(delegate()
                {
                    try
                    {
                        int code;
                        string err;
                        string txt = RunCmdInDirEx(wingetPath, "install --id Apple.iTunes -e --accept-package-agreements --accept-source-agreements --disable-interactivity", 240000, out code, out err);
                        InvalidateDriverCache();
                        LogLine("[INFO] Winget Apple.iTunes exit=" + code + " " + txt);
                        if (code != 0)
                        {
                            try { Process.Start(new ProcessStartInfo("https://www.apple.com/itunes/download/win64") { UseShellExecute = true }); } catch { }
                        }
                    }
                    catch { }
                });
                res["ok"] = true;
                res["mode"] = "winget";
                res["message"] = "Dang tu dong cai Apple Driver / iTunes qua winget (co the mat 1-2 phut).";
                return res;
            }
            try
            {
                Process.Start(new ProcessStartInfo("https://www.apple.com/itunes/download/win64") { UseShellExecute = true });
            }
            catch { }
            res["ok"] = true;
            res["mode"] = "installer_url";
            res["message"] = "Da mo link tai bo cai Apple iTunes chinh thuc (cai xong bam Kiem tra lai).";
            return res;
        }

        private string MapAppleProductName(string pt)
        {
            string s = (pt ?? "").Trim();
            if (string.IsNullOrEmpty(s)) return "iPhone / iPad";
            Dictionary<string, string> m = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            m["iPhone11,2"] = "iPhone XS"; m["iPhone11,4"] = "iPhone XS Max"; m["iPhone11,6"] = "iPhone XS Max"; m["iPhone11,8"] = "iPhone XR";
            m["iPhone12,1"] = "iPhone 11"; m["iPhone12,3"] = "iPhone 11 Pro"; m["iPhone12,5"] = "iPhone 11 Pro Max"; m["iPhone12,8"] = "iPhone SE (Gen 2)";
            m["iPhone13,1"] = "iPhone 12 mini"; m["iPhone13,2"] = "iPhone 12"; m["iPhone13,3"] = "iPhone 12 Pro"; m["iPhone13,4"] = "iPhone 12 Pro Max";
            m["iPhone14,2"] = "iPhone 13 Pro"; m["iPhone14,3"] = "iPhone 13 Pro Max"; m["iPhone14,4"] = "iPhone 13 mini"; m["iPhone14,5"] = "iPhone 13";
            m["iPhone14,6"] = "iPhone SE (Gen 3)"; m["iPhone14,7"] = "iPhone 14"; m["iPhone14,8"] = "iPhone 14 Plus";
            m["iPhone15,2"] = "iPhone 14 Pro"; m["iPhone15,3"] = "iPhone 14 Pro Max"; m["iPhone15,4"] = "iPhone 15"; m["iPhone15,5"] = "iPhone 15 Plus";
            m["iPhone16,1"] = "iPhone 15 Pro"; m["iPhone16,2"] = "iPhone 15 Pro Max";
            m["iPhone17,1"] = "iPhone 16 Pro"; m["iPhone17,2"] = "iPhone 16 Pro Max"; m["iPhone17,3"] = "iPhone 16"; m["iPhone17,4"] = "iPhone 16 Plus"; m["iPhone17,5"] = "iPhone 16e";
            m["iPhone18,1"] = "iPhone 17 Pro"; m["iPhone18,2"] = "iPhone 17 Pro Max"; m["iPhone18,3"] = "iPhone 17"; m["iPhone18,4"] = "iPhone Air";
            string mapped;
            return m.TryGetValue(s, out mapped) ? mapped : s;
        }

        private Dictionary<string, string> ParseKvLines(string raw)
        {
            Dictionary<string, string> d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrEmpty(raw)) return d;
            string[] lines = raw.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < lines.Length; i++)
            {
                int idx = lines[i].IndexOf(':');
                if (idx <= 0) continue;
                string k = lines[i].Substring(0, idx).Trim();
                string v = lines[i].Substring(idx + 1).Trim();
                if (!string.IsNullOrEmpty(k)) d[k] = v;
            }
            return d;
        }

        private Dictionary<string, object> DetectBackupDevices()
        {
            ToolPaths tp = LocateTools();
            Dictionary<string, object> drv = DetectDrivers(false);
            bool appleUsb = drv.ContainsKey("appleUsb") && Convert.ToBoolean(drv["appleUsb"]);
            bool appleUsbmuxRunning = drv.ContainsKey("appleUsbmuxRunning") && Convert.ToBoolean(drv["appleUsbmuxRunning"]);
            bool hasIosTools = !string.IsNullOrEmpty(tp.iosIdPath) && !string.IsNullOrEmpty(tp.iosBackupPath);
            List<Dictionary<string, object>> devices = new List<Dictionary<string, object>>();

            // 1. Android ADB
            if (!string.IsNullOrEmpty(tp.adbPath) && File.Exists(tp.adbPath))
            {
                string devOut = RunCmd(tp.adbPath, "devices -l", 2500);
                string[] lines = (devOut ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < lines.Length; i++)
                {
                    string ln = lines[i].Trim();
                    if (ln.StartsWith("List of", StringComparison.OrdinalIgnoreCase) || ln.StartsWith("*", StringComparison.Ordinal)) continue;
                    Match dm = Regex.Match(ln, @"^([^\s]+)\s+(device|unauthorized|offline)\b");
                    if (!dm.Success) continue;
                    string ser = dm.Groups[1].Value;
                    string st = dm.Groups[2].Value.ToLowerInvariant();
                    Dictionary<string, object> item = new Dictionary<string, object>();
                    item["platform"] = "android";
                    item["id"] = ser;
                    item["serial"] = ser;

                    if (st == "device")
                    {
                        string sh = RunCmd(tp.adbPath, "-s \"" + ser + "\" shell \"echo 'MFR='$(getprop ro.product.manufacturer); echo 'BRAND='$(getprop ro.product.brand); echo 'MOD='$(getprop ro.product.model); echo 'MKT='$(getprop ro.product.marketname); echo 'OMKT='$(getprop ro.vendor.oplus.market.name); echo 'CMKT='$(getprop ro.config.marketing_name); echo 'OS='$(getprop ro.build.version.release); echo 'BAT='$(dumpsys battery 2>/dev/null | grep -m1 'level:' | tr -dc '0-9'); echo 'DF='$(df -k /sdcard 2>/dev/null | tail -n 1)\"", 3500);
                        Dictionary<string, string> kv = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                        string[] sLines = (sh ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                        for (int k = 0; k < sLines.Length; k++)
                        {
                            int eq = sLines[k].IndexOf('=');
                            if (eq > 0) kv[sLines[k].Substring(0, eq).Trim()] = sLines[k].Substring(eq + 1).Trim();
                        }
                        string mfr = kv.ContainsKey("MFR") ? kv["MFR"] : "";
                        string br = kv.ContainsKey("BRAND") ? kv["BRAND"] : mfr;
                        string mod = kv.ContainsKey("MOD") ? kv["MOD"] : "";
                        string mkt = kv.ContainsKey("MKT") && !string.IsNullOrEmpty(kv["MKT"]) ? kv["MKT"]
                            : (kv.ContainsKey("OMKT") && !string.IsNullOrEmpty(kv["OMKT"]) ? kv["OMKT"]
                            : (kv.ContainsKey("CMKT") ? kv["CMKT"] : ""));
                        string disp = !string.IsNullOrEmpty(mkt) ? mkt : (!string.IsNullOrEmpty(mod) ? (br + " " + mod).Trim() : ser);
                        string osVer = kv.ContainsKey("OS") ? kv["OS"] : "";
                        string batRaw = kv.ContainsKey("BAT") ? kv["BAT"] : "";
                        string bat = string.IsNullOrEmpty(batRaw) ? "" : (batRaw + "%");

                        long sTot = 0, sUsed = 0, sFree = 0;
                        string dfLine = kv.ContainsKey("DF") ? kv["DF"] : "";
                        Match dfM = Regex.Match(dfLine, @"(\d+)\s+(\d+)\s+(\d+)\s+\d+%");
                        if (dfM.Success)
                        {
                            long kTot, kUsed, kFree;
                            if (long.TryParse(dfM.Groups[1].Value, out kTot)) sTot = kTot * 1024L;
                            if (long.TryParse(dfM.Groups[2].Value, out kUsed)) sUsed = kUsed * 1024L;
                            if (long.TryParse(dfM.Groups[3].Value, out kFree)) sFree = kFree * 1024L;
                        }

                        item["state"] = "ready";
                        item["brand"] = br;
                        item["model"] = mod;
                        item["displayName"] = disp;
                        item["osVersion"] = string.IsNullOrEmpty(osVer) ? "Android" : ("Android " + osVer);
                        item["battery"] = bat;
                        item["storageTotalBytes"] = sTot;
                        item["storageUsedBytes"] = sUsed;
                        item["storageFreeBytes"] = sFree;
                    }
                    else if (st == "unauthorized")
                    {
                        Match modM = Regex.Match(ln, @"\bmodel:([^\s]+)");
                        string rawMod = modM.Success ? modM.Groups[1].Value.Replace('_', '-') : "";
                        item["state"] = "unauthorized";
                        item["brand"] = "Android";
                        if (!string.IsNullOrEmpty(rawMod)) item["model"] = rawMod;
                        item["displayName"] = string.IsNullOrEmpty(rawMod) ? "Android (chua cap quyen Go loi USB)" : (rawMod + " (chua cap quyen Go loi USB)");
                        item["hint"] = "Mo khoa dien thoai va bam 'Cho phep go loi USB' (Allow USB debugging).";
                    }
                    else
                    {
                        Match modM = Regex.Match(ln, @"\bmodel:([^\s]+)");
                        string rawMod = modM.Success ? modM.Groups[1].Value.Replace('_', '-') : "";
                        item["state"] = "offline";
                        item["brand"] = "Android";
                        if (!string.IsNullOrEmpty(rawMod)) item["model"] = rawMod;
                        item["displayName"] = string.IsNullOrEmpty(rawMod) ? "Android (Offline)" : (rawMod + " (Offline)");
                        item["hint"] = "Rut cam lai cap USB hoac tat/bat lai Go loi USB.";
                    }
                    devices.Add(item);
                }
            }

            // 2. Apple iPhone / iPad
            int iosCountFound = 0;
            if (hasIosTools && appleUsb)
            {
                string idRaw = RunCmdInDir(tp.iosIdPath, "-l", 2500);
                string[] uLines = (idRaw ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                HashSet<string> seenUdid = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                for (int i = 0; i < uLines.Length; i++)
                {
                    string udid = uLines[i].Trim();
                    if (udid.Length < 10 || !seenUdid.Add(udid)) continue;
                    iosCountFound++;

                    Dictionary<string, object> item = new Dictionary<string, object>();
                    item["platform"] = "ios";
                    item["id"] = udid;
                    item["udid"] = udid;
                    item["brand"] = "Apple";

                    int pCode = -1;
                    string pErr;
                    string pairTxt = string.IsNullOrEmpty(tp.iosPairPath) ? "" : RunCmdInDirEx(tp.iosPairPath, "-u \"" + udid + "\" validate", 2000, out pCode, out pErr);
                    bool trusted = pCode == 0 || (pairTxt ?? "").IndexOf("SUCCESS", StringComparison.OrdinalIgnoreCase) >= 0;

                    if (trusted && !string.IsNullOrEmpty(tp.iosInfoPath))
                    {
                        string infoRaw = RunCmdInDir(tp.iosInfoPath, "-u \"" + udid + "\"", 2500);
                        Dictionary<string, string> ikv = ParseKvLines(infoRaw);
                        string pt = ikv.ContainsKey("ProductType") ? ikv["ProductType"] : "";
                        string pv = ikv.ContainsKey("ProductVersion") ? ikv["ProductVersion"] : "";
                        string dName = ikv.ContainsKey("DeviceName") ? ikv["DeviceName"] : "";
                        string ser = ikv.ContainsKey("SerialNumber") ? ikv["SerialNumber"] : udid;
                        string comm = MapAppleProductName(pt);

                        long iTot = 0, iUsed = 0, iFree = 0;
                        string diskRaw = RunCmdInDir(tp.iosInfoPath, "-u \"" + udid + "\" -q com.apple.disk_usage", 2000);
                        Dictionary<string, string> dkv = ParseKvLines(diskRaw);
                        long capVal = 0, availVal = 0;
                        if (dkv.ContainsKey("TotalDataCapacity")) long.TryParse(dkv["TotalDataCapacity"], out capVal);
                        else if (dkv.ContainsKey("TotalDiskCapacity")) long.TryParse(dkv["TotalDiskCapacity"], out capVal);
                        if (dkv.ContainsKey("TotalDataAvailable")) long.TryParse(dkv["TotalDataAvailable"], out availVal);
                        if (capVal > 0)
                        {
                            iTot = capVal;
                            iFree = Math.Max(0, availVal);
                            iUsed = Math.Max(0, capVal - iFree);
                        }

                        string bat = "";
                        string batRaw = RunCmdInDir(tp.iosInfoPath, "-u \"" + udid + "\" -q com.apple.mobile.battery", 1500);
                        Dictionary<string, string> bkv = ParseKvLines(batRaw);
                        if (bkv.ContainsKey("BatteryCurrentCapacity")) bat = bkv["BatteryCurrentCapacity"] + "%";

                        item["state"] = "ready";
                        item["model"] = pt;
                        item["deviceName"] = dName;
                        item["displayName"] = !string.IsNullOrEmpty(dName) ? (comm + " (" + dName + ")") : comm;
                        item["osVersion"] = string.IsNullOrEmpty(pv) ? "iOS" : ("iOS " + pv);
                        item["serial"] = ser;
                        item["battery"] = bat;
                        item["storageTotalBytes"] = iTot;
                        item["storageUsedBytes"] = iUsed;
                        item["storageFreeBytes"] = iFree;
                    }
                    else
                    {
                        item["state"] = "untrusted";
                        item["displayName"] = "iPhone / iPad (chua Tin cay may tinh)";
                        item["hint"] = "Mo khoa man hinh iPhone -> bam 'Tin cay may tinh nay' -> nhap mat ma, hoac bam nut 'Gui yeu cau Tin cay'.";
                    }
                    devices.Add(item);
                }
            }

            if (iosCountFound == 0)
            {
                bool hasAppleUsbDev = false;
                try
                {
                    using (ManagementObjectSearcher apSearch = new ManagementObjectSearcher(
                        "SELECT DeviceID FROM Win32_PnPEntity WHERE Status='OK' AND DeviceID LIKE '%VID_05AC%'"))
                    {
                        foreach (ManagementObject mo in apSearch.Get()) { hasAppleUsbDev = true; break; }
                    }
                }
                catch { }
                if (hasAppleUsbDev)
                {
                    Dictionary<string, object> apHint = new Dictionary<string, object>();
                    apHint["platform"] = "ios";
                    apHint["id"] = "apple_usb";
                    apHint["brand"] = "Apple";
                    if (!appleUsb)
                    {
                        apHint["state"] = "driver_missing";
                        apHint["displayName"] = "iPhone / iPad (thieu Driver Apple USB)";
                        apHint["hint"] = "May tinh chua co Apple Mobile Device Driver / iTunes. Bam nut 'Cai Driver Apple' phia tren.";
                    }
                    else if (!appleUsbmuxRunning)
                    {
                        apHint["state"] = "driver_missing";
                        apHint["displayName"] = "iPhone / iPad (chua chay dich vu Apple)";
                        apHint["hint"] = "Dich vu Apple Mobile Device (iTunes / Apple Devices) chua chay tren Windows. Hay mo iTunes hoac bam 'Cai Driver Apple' roi quet lai.";
                    }
                    else if (!hasIosTools)
                    {
                        apHint["state"] = "tools_missing";
                        apHint["displayName"] = "iPhone / iPad (chua tai bo cong cu iOS)";
                        apHint["hint"] = "Bam nut 'Cai bo cong cu iPhone' phia tren (~10 giay) de doc may & sao luu.";
                    }
                    else
                    {
                        apHint["state"] = "locked";
                        apHint["displayName"] = "iPhone / iPad (chua nhan ket noi)";
                        apHint["hint"] = "Mo khoa iPhone va rut cam lai cap USB neu may chua hoi 'Tin cay may tinh nay'.";
                    }
                    devices.Add(apHint);
                }
            }

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["devices"] = devices.ToArray();
            return res;
        }

        private Dictionary<string, object> PairIosDevice(string udid)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.iosPairPath) || string.IsNullOrEmpty(udid))
            {
                res["ok"] = false;
                res["error"] = "Chua co cong cu iOS hoac thieu UDID.";
                return res;
            }
            int code;
            string err;
            string outTxt = RunCmdInDirEx(tp.iosPairPath, "-u \"" + udid.Trim() + "\" pair", 5000, out code, out err);
            string msg = (outTxt + " " + err).Trim();
            res["ok"] = code == 0 || msg.IndexOf("SUCCESS", StringComparison.OrdinalIgnoreCase) >= 0;
            res["message"] = string.IsNullOrEmpty(msg) ? "Da gui yeu cau Tin cay toi iPhone — hay mo khoa va xac nhan tren dien thoai." : msg;
            return res;
        }

        private Dictionary<string, object> ScanAndroidBackupCategories(string serial)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.adbPath) || string.IsNullOrEmpty(serial))
            {
                res["ok"] = false;
                res["error"] = "Thieu ADB hoac serial may Android.";
                return res;
            }

            string cmd = "echo '__CAT__:photos'; du -sk /sdcard/DCIM /sdcard/Pictures 2>/dev/null; "
                + "echo '__CAT__:videos'; du -sk /sdcard/Movies 2>/dev/null; "
                + "echo '__CAT__:downloads'; du -sk /sdcard/Download 2>/dev/null; "
                + "echo '__CAT__:documents'; du -sk /sdcard/Documents 2>/dev/null; "
                + "echo '__CAT__:audio'; du -sk /sdcard/Music /sdcard/Recordings /sdcard/Record /sdcard/Sounds /sdcard/MIUI/sound_recorder /sdcard/Podcasts 2>/dev/null; "
                + "echo '__CAT__:zalo_media'; du -sk /sdcard/Zalo /sdcard/Android/media/com.zing.zalo /sdcard/Android/media/com.whatsapp /sdcard/Android/media/com.facebook.orca 2>/dev/null; "
                + "echo '__CAT__:contacts_vcf'; (for d in /sdcard /sdcard/Download /sdcard/Documents /sdcard/Contacts; do [ -d \\\"$d\\\" ] && find \\\"$d\\\" -maxdepth 2 -iname '*.vcf' 2>/dev/null; done) | sort -u | while IFS= read -r f; do du -sk \\\"$f\\\" 2>/dev/null; done; "
                + "echo '__CAT__:apks'; pm list packages -3 -f 2>/dev/null | sed 's/^package://;s/=[^=]*$//' | while IFS= read -r p; do [ -f \\\"$p\\\" ] && du -sk \\\"$p\\\" 2>/dev/null; done";

            string raw = RunCmd(tp.adbPath, "-s \"" + serial.Trim() + "\" shell \"" + cmd + "\"", 18000);
            Dictionary<string, long> kbMap = new Dictionary<string, long>();
            Dictionary<string, int> countMap = new Dictionary<string, int>();
            string curCat = "";
            string[] lines = (raw ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            for (int i = 0; i < lines.Length; i++)
            {
                string ln = lines[i].Trim();
                if (ln.StartsWith("__CAT__:", StringComparison.Ordinal))
                {
                    curCat = ln.Substring(8).Trim();
                    continue;
                }
                if (string.IsNullOrEmpty(curCat)) continue;
                Match m = Regex.Match(ln, @"^(\d+)\s+(.+)$");
                if (m.Success)
                {
                    long kb;
                    if (long.TryParse(m.Groups[1].Value, out kb))
                    {
                        if (!kbMap.ContainsKey(curCat)) kbMap[curCat] = 0;
                        kbMap[curCat] += kb;
                        if (!countMap.ContainsKey(curCat)) countMap[curCat] = 0;
                        countMap[curCat]++;
                    }
                }
            }

            string[,] defs = new[,] {
                { "photos", "Anh / Camera / Man hinh", "DCIM, Pictures", "1" },
                { "videos", "Video / Phim", "Movies", "1" },
                { "downloads", "Tai ve (Downloads)", "Thu muc Download", "1" },
                { "documents", "Tai lieu (Documents)", "PDF, Word, Excel...", "1" },
                { "audio", "Am thanh / Ghi am / Nhac", "Music, Recordings, Ghi am", "1" },
                { "zalo_media", "Anh/Video Zalo & MXH", "Luu tu Zalo, Messenger, WhatsApp", "1" },
                { "contacts_vcf", "Danh ba da xuat (.vcf)", "Tu dong gom file .vcf tren bo nho", "1" },
                { "apks", "Bo cai App da tai (.apk)", "App ben thu 3 (khong gom du lieu dang nhap)", "0" }
            };

            List<Dictionary<string, object>> cats = new List<Dictionary<string, object>>();
            for (int i = 0; i < defs.GetLength(0); i++)
            {
                string id = defs[i, 0];
                long kb = kbMap.ContainsKey(id) ? kbMap[id] : 0;
                int cnt = countMap.ContainsKey(id) ? countMap[id] : 0;
                Dictionary<string, object> c = new Dictionary<string, object>();
                c["id"] = id;
                c["label"] = defs[i, 1];
                c["hint"] = defs[i, 2];
                c["defaultOn"] = defs[i, 3] == "1";
                c["bytes"] = kb * 1024L;
                c["itemCount"] = cnt;
                cats.Add(c);
            }

            res["ok"] = true;
            res["serial"] = serial;
            res["categories"] = cats.ToArray();
            return res;
        }

        private Dictionary<string, object> StartBackupJob(Dictionary<string, object> body)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            if (IsAnyJobBusy())
            {
                res["ok"] = false;
                res["error"] = "Dang co tien trinh Up ROM, tai file hoac sao luu khac dang chay.";
                return res;
            }

            string platform = GetStr(body, "platform").Trim().ToLowerInvariant();
            string deviceId = GetStr(body, "deviceId").Trim();
            if ((platform != "android" && platform != "ios") || string.IsNullOrEmpty(deviceId))
            {
                res["ok"] = false;
                res["error"] = "Chua chon thiet bi hop le de sao luu.";
                return res;
            }

            ToolPaths tp = LocateTools();
            if (platform == "android" && (string.IsNullOrEmpty(tp.adbPath) || !File.Exists(tp.adbPath)))
            {
                res["ok"] = false;
                res["error"] = "Chua cai ADB (Platform-Tools) tren may tinh.";
                return res;
            }
            if (platform == "ios" && (string.IsNullOrEmpty(tp.iosBackupPath) || !File.Exists(tp.iosBackupPath)))
            {
                res["ok"] = false;
                res["error"] = "Chua cai bo cong cu sao luu iPhone (idevicebackup2).";
                return res;
            }

            string customerName = GetStr(body, "customerName").Trim();
            string ticketId = GetStr(body, "ticketId").Trim();
            string note = GetStr(body, "note").Trim();
            long estimatedBytes = GetLong(body, "estimatedBytes", 0);
            List<string> categories = GetStrList(body, "categories");
            if (platform == "android" && categories.Count == 0)
            {
                res["ok"] = false;
                res["error"] = "Hay chon it nhat 1 nhom du lieu de sao luu.";
                return res;
            }
            if (platform == "ios" && categories.Count == 0)
            {
                categories.Add("ios_full");
            }

            Dictionary<string, object> devInfo = null;
            if (body != null && body.ContainsKey("deviceInfo"))
            {
                devInfo = body["deviceInfo"] as Dictionary<string, object>;
            }
            string displayName = devInfo != null ? GetStr(devInfo, "displayName").Trim() : deviceId;
            string model = devInfo != null ? GetStr(devInfo, "model").Trim() : "";
            string brand = devInfo != null ? GetStr(devInfo, "brand").Trim() : (platform == "ios" ? "Apple" : "Android");
            string osVer = devInfo != null ? GetStr(devInfo, "osVersion").Trim() : "";
            string serial = devInfo != null ? GetStr(devInfo, "serial").Trim() : deviceId;
            if (string.IsNullOrEmpty(displayName)) displayName = string.IsNullOrEmpty(model) ? deviceId : model;

            try { if (!Directory.Exists(_backupRootDir)) Directory.CreateDirectory(_backupRootDir); }
            catch (Exception ex)
            {
                res["ok"] = false;
                res["error"] = "Khong tao duoc thu muc luu: " + ex.Message;
                return res;
            }

            long freeBytes, totalBytes;
            GetDriveSpace(_backupRootDir, out freeBytes, out totalBytes);
            long needed = Math.Max(0L, estimatedBytes) + 536870912L;
            if (totalBytes > 0 && freeBytes < needed)
            {
                double freeGb = Math.Round(freeBytes / (1024.0 * 1024.0 * 1024.0), 2);
                double needGb = Math.Round(needed / (1024.0 * 1024.0 * 1024.0), 2);
                res["ok"] = false;
                res["error"] = string.Format("O dia khong du dung luong trong (con {0} GB, can toi thieu {1} GB gom 0.5 GB du phong).", freeGb, needGb);
                return res;
            }

            string tsPart = DateTime.Now.ToString("yyyy-MM-dd_HHmm");
            string tkSlug = !string.IsNullOrEmpty(ticketId) ? ("t" + SanitizeAsciiSlug(ticketId, 16)) : "noTicket";
            string cuSlug = SanitizeAsciiSlug(customerName, 24);
            if (string.IsNullOrEmpty(cuSlug)) cuSlug = "Khach";
            string mdSlug = SanitizeAsciiSlug(!string.IsNullOrEmpty(displayName) ? displayName : model, 24);
            if (string.IsNullOrEmpty(mdSlug)) mdSlug = platform;

            string baseId = tsPart + "_" + tkSlug + "_" + cuSlug + "_" + mdSlug;
            string backupId = baseId;
            string targetDir = Path.Combine(_backupRootDir, backupId);
            int seq = 2;
            while (Directory.Exists(targetDir))
            {
                backupId = baseId + "_" + seq;
                targetDir = Path.Combine(_backupRootDir, backupId);
                seq++;
            }
            Directory.CreateDirectory(targetDir);

            long nowMs = NowUnixMs();
            lock (_backupLock)
            {
                _backup = new BackupJobState();
                _backup.running = true;
                _backup.mode = "backup";
                _backup.platform = platform;
                _backup.backupId = backupId;
                _backup.targetDir = targetDir;
                _backup.deviceName = displayName;
                _backup.model = model;
                _backup.serial = serial;
                _backup.bytesTotal = estimatedBytes;
                _backup.startedAtMs = nowMs;
                _backup.updatedAtMs = nowMs;
                _backup.stageMsg = "Dang chuan bi sao luu...";
                _backup.detail = targetDir;
            }
            AddBackupLog("Bat dau sao luu [" + platform.ToUpperInvariant() + "] " + displayName + " -> " + targetDir);

            Task.Run(delegate()
            {
                try
                {
                    if (platform == "android")
                    {
                        ExecuteAndroidBackup(tp.adbPath, deviceId, targetDir, categories, estimatedBytes);
                    }
                    else
                    {
                        ExecuteIosBackup(tp.iosBackupPath, deviceId, targetDir, estimatedBytes);
                    }

                    long finalBytes;
                    int finalFiles;
                    ComputeDirStats(targetDir, out finalBytes, out finalFiles);

                    if (platform == "android" && finalFiles == 0 && estimatedBytes >= 1048576L)
                    {
                        throw new InvalidOperationException("Khong keo duoc tep nao du du kien co du lieu — hay kiem tra ket noi USB va cap quyen tren dien thoai.");
                    }

                    Dictionary<string, object> meta = new Dictionary<string, object>();
                    meta["id"] = backupId;
                    meta["platform"] = platform;
                    meta["deviceName"] = displayName;
                    meta["model"] = model;
                    meta["brand"] = brand;
                    meta["osVersion"] = osVer;
                    meta["serial"] = serial;
                    meta["udid"] = platform == "ios" ? deviceId : "";
                    meta["customerName"] = customerName;
                    meta["ticketId"] = ticketId;
                    meta["note"] = note;
                    meta["categories"] = categories.ToArray();
                    meta["totalBytes"] = finalBytes;
                    meta["fileCount"] = finalFiles;
                    meta["createdAtIso"] = DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ssK");
                    meta["createdAtMs"] = nowMs;
                    meta["status"] = "completed";

                    string metaPath = Path.Combine(targetDir, "tt-backup-meta.json");
                    File.WriteAllText(metaPath, _json.Serialize(meta), new UTF8Encoding(false));

                    lock (_backupLock)
                    {
                        _backup.running = false;
                        _backup.done = true;
                        _backup.ok = true;
                        _backup.pct = 100;
                        _backup.pctExact = 100;
                        _backup.bytesDone = finalBytes;
                        _backup.bytesTotal = finalBytes > 0 ? finalBytes : _backup.bytesTotal;
                        _backup.filesDone = finalFiles;
                        _backup.filesTotal = finalFiles;
                        _backup.speed = "0 MB/s";
                        _backup.stageMsg = "Hoan tat sao luu du lieu (100%)";
                        _backup.detail = finalFiles + " tep \u00b7 " + backupId;
                        _backup.meta = meta;
                        _backup.finishedAtMs = NowUnixMs();
                        _backup.updatedAtMs = _backup.finishedAtMs;
                    }
                    AddBackupLog("HOAN TAT sao luu! Tong " + finalFiles + " tep.");
                }
                catch (OperationCanceledException)
                {
                    try { Thread.Sleep(200); if (Directory.Exists(targetDir)) Directory.Delete(targetDir, true); } catch { }
                    lock (_backupLock)
                    {
                        _backup.running = false;
                        _backup.done = true;
                        _backup.ok = false;
                        _backup.aborted = true;
                        _backup.speed = "0 MB/s";
                        _backup.stageMsg = "Da dung sao luu theo yeu cau";
                        _backup.error = "Da dung theo yeu cau nguoi dung.";
                        _backup.finishedAtMs = NowUnixMs();
                        _backup.updatedAtMs = _backup.finishedAtMs;
                    }
                    AddBackupLog("Da dung tien trinh sao luu va don thu muc tam.");
                }
                catch (Exception ex)
                {
                    try
                    {
                        Thread.Sleep(150);
                        long pBytes = 0;
                        int pFiles = 0;
                        ComputeDirStats(targetDir, out pBytes, out pFiles);
                        if (pFiles == 0)
                        {
                            if (Directory.Exists(targetDir)) Directory.Delete(targetDir, true);
                        }
                        else if (Directory.Exists(targetDir))
                        {
                            Dictionary<string, object> pMeta = new Dictionary<string, object>();
                            pMeta["id"] = backupId;
                            pMeta["platform"] = platform;
                            pMeta["deviceName"] = displayName;
                            pMeta["model"] = model;
                            pMeta["brand"] = brand;
                            pMeta["osVersion"] = osVer;
                            pMeta["serial"] = serial;
                            pMeta["udid"] = platform == "ios" ? deviceId : "";
                            pMeta["customerName"] = customerName;
                            pMeta["ticketId"] = ticketId;
                            pMeta["note"] = note;
                            pMeta["categories"] = categories.ToArray();
                            pMeta["totalBytes"] = pBytes;
                            pMeta["fileCount"] = pFiles;
                            pMeta["createdAtIso"] = DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ssK");
                            pMeta["createdAtMs"] = nowMs;
                            pMeta["status"] = "incomplete";
                            pMeta["error"] = ex.Message;
                            File.WriteAllText(Path.Combine(targetDir, "tt-backup-meta.json"), _json.Serialize(pMeta), new UTF8Encoding(false));
                        }
                    }
                    catch { }
                    lock (_backupLock)
                    {
                        _backup.running = false;
                        _backup.done = true;
                        _backup.ok = false;
                        _backup.speed = "0 MB/s";
                        _backup.stageMsg = "Sao luu chua hoan tat";
                        _backup.error = ex.Message;
                        _backup.finishedAtMs = NowUnixMs();
                        _backup.updatedAtMs = _backup.finishedAtMs;
                    }
                    AddBackupLog("[LOI] " + ex.Message);
                }
                finally
                {
                    lock (_backupLock) { _backup.activeProc = null; }
                }
            });

            res["ok"] = true;
            res["backupId"] = backupId;
            res["targetDir"] = targetDir;
            return res;
        }

        private void ExecuteAndroidBackup(string adbPath, string serial, string targetDir, List<string> categories, long estimatedBytes)
        {
            if (!IsAdbDeviceOnline(adbPath, serial))
            {
                throw new InvalidOperationException("Mat ket noi voi may Android — hay kiem tra cap USB va cap quyen Go loi USB.");
            }
            Dictionary<string, string[]> folderMap = new Dictionary<string, string[]>();
            folderMap["photos"] = new[] { "DCIM", "Pictures" };
            folderMap["videos"] = new[] { "Movies" };
            folderMap["downloads"] = new[] { "Download" };
            folderMap["documents"] = new[] { "Documents" };
            folderMap["audio"] = new[] { "Music", "Recordings", "Record", "Sounds", "MIUI/sound_recorder", "Podcasts" };
            folderMap["zalo_media"] = new[] { "Zalo", "Android/media/com.zing.zalo", "Android/media/com.whatsapp", "Android/media/com.facebook.orca" };

            string sdcardDest = Path.Combine(targetDir, "sdcard");
            Directory.CreateDirectory(sdcardDest);

            long prevBytes = 0;
            long prevMs = NowUnixMs();
            System.Threading.Timer statTimer = new System.Threading.Timer(delegate(object state)
            {
                try
                {
                    if (!IsBackupBusy() || IsBackupAborted()) return;
                    long cb;
                    int cf;
                    ComputeDirStats(targetDir, out cb, out cf);
                    long now = NowUnixMs();
                    double dt = Math.Max(0.2, (now - prevMs) / 1000.0);
                    double mbps = Math.Max(0.0, (cb - prevBytes) / (1024.0 * 1024.0 * dt));
                    prevBytes = cb;
                    prevMs = now;
                    double pct = estimatedBytes > 0 ? Math.Min(98.5, cb * 100.0 / estimatedBytes) : Math.Min(95.0, cf > 0 ? 15.0 + Math.Log10(cf + 1) * 20.0 : 5.0);
                    lock (_backupLock)
                    {
                        if (!_backup.running || _backup.aborted) return;
                        _backup.bytesDone = cb;
                        _backup.filesDone = cf;
                        _backup.pctExact = Math.Max(_backup.pctExact, pct);
                        _backup.pct = (int)Math.Round(_backup.pctExact);
                        _backup.speed = mbps.ToString("0.0", CultureInfo.InvariantCulture) + " MB/s";
                        _backup.updatedAtMs = now;
                    }
                }
                catch { }
            }, null, 600, 700);

            try
            {
                for (int cIdx = 0; cIdx < categories.Count; cIdx++)
                {
                    if (IsBackupAborted()) throw new OperationCanceledException();
                    string cat = categories[cIdx];

                    if (folderMap.ContainsKey(cat))
                    {
                        string[] rels = folderMap[cat];
                        for (int r = 0; r < rels.Length; r++)
                        {
                            if (IsBackupAborted()) throw new OperationCanceledException();
                            string rel = rels[r];
                            string remote = "/sdcard/" + rel;
                            string chk = RunCmd(adbPath, "-s \"" + serial + "\" shell \"[ -d '" + remote + "' ] && echo HASDIR\"", 3000);
                            if ((chk ?? "").IndexOf("HASDIR", StringComparison.Ordinal) < 0) continue;

                            SetBackupProgress(-1, "Dang keo thu muc " + rel + "...", "ADB pull " + remote, -1, -1, null);
                            string relWin = rel.Replace('/', '\\');
                            string parentRel = Path.GetDirectoryName(relWin);
                            string destParent = string.IsNullOrEmpty(parentRel) ? sdcardDest : Path.Combine(sdcardDest, parentRel);
                            Directory.CreateDirectory(destParent);

                            string pullTail;
                            int pullRc = RunAbortableBackupCmdSoft(adbPath, "-s \"" + serial + "\" pull -a \"" + remote + "\" \"" + destParent + "\"", Path.GetDirectoryName(adbPath) ?? _toolsDir, 3600000, out pullTail);
                            if (pullRc != 0 && !IsBackupAborted() && (pullTail.IndexOf("utime", StringComparison.OrdinalIgnoreCase) >= 0 || pullTail.IndexOf("preserve", StringComparison.OrdinalIgnoreCase) >= 0 || pullTail.IndexOf("not permitted", StringComparison.OrdinalIgnoreCase) >= 0))
                            {
                                AddBackupLog("[WARN] Thu lai keo " + remote + " khong giu timestamp...");
                                pullRc = RunAbortableBackupCmdSoft(adbPath, "-s \"" + serial + "\" pull \"" + remote + "\" \"" + destParent + "\"", Path.GetDirectoryName(adbPath) ?? _toolsDir, 3600000, out pullTail);
                            }
                            if (pullRc != 0 && !IsBackupAborted())
                            {
                                if (!string.IsNullOrEmpty(pullTail)) AddBackupLog("[ADB] " + pullTail);
                                throw new InvalidOperationException("Loi sao luu " + remote + " (ma " + pullRc + ")" + (string.IsNullOrEmpty(pullTail) ? "." : (": " + pullTail)));
                            }
                            AddBackupLog("Da sao luu " + remote);
                        }
                    }
                    else if (cat == "contacts_vcf")
                    {
                        SetBackupProgress(-1, "Dang quet file danh ba (.vcf)...", "Quet bo nho may", -1, -1, null);
                        string found = RunCmd(adbPath, "-s \"" + serial + "\" shell \"for d in /sdcard /sdcard/Download /sdcard/Documents /sdcard/Contacts; do [ -d \\\"$d\\\" ] && find \\\"$d\\\" -maxdepth 2 -iname '*.vcf' 2>/dev/null; done\"", 6000);
                        string[] vcfLines = (found ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                        if (vcfLines.Length > 0)
                        {
                            string vcfDir = Path.Combine(targetDir, "contacts_vcf");
                            Directory.CreateDirectory(vcfDir);
                            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                            for (int v = 0; v < vcfLines.Length; v++)
                            {
                                if (IsBackupAborted()) throw new OperationCanceledException();
                                string rPath = vcfLines[v].Trim();
                                if (string.IsNullOrEmpty(rPath) || !seen.Add(rPath)) continue;
                                string fname = SanitizeAsciiSlug(Path.GetFileNameWithoutExtension(rPath), 40);
                                if (string.IsNullOrEmpty(fname)) fname = "contacts_" + (v + 1);
                                string localVcf = Path.Combine(vcfDir, fname + ".vcf");
                                int vIdx = 2;
                                while (File.Exists(localVcf))
                                {
                                    localVcf = Path.Combine(vcfDir, fname + "_" + vIdx + ".vcf");
                                    vIdx++;
                                }
                                RunAbortableBackupCmd(adbPath, "-s \"" + serial + "\" pull -a \"" + rPath + "\" \"" + localVcf + "\"", Path.GetDirectoryName(adbPath) ?? _toolsDir, 60000);
                            }
                            AddBackupLog("Da keo " + seen.Count + " tep danh ba .vcf");
                        }
                    }
                    else if (cat == "apks")
                    {
                        SetBackupProgress(-1, "Dang sao luu file cai App (.apk)...", "Doc danh sach app ben thu 3", -1, -1, null);
                        string pkgOut = RunCmd(adbPath, "-s \"" + serial + "\" shell \"pm list packages -3 -f\"", 10000);
                        string[] pLines = (pkgOut ?? "").Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                        if (pLines.Length > 0)
                        {
                            string apkDir = Path.Combine(targetDir, "apks");
                            Directory.CreateDirectory(apkDir);
                            int savedApks = 0;
                            for (int p = 0; p < pLines.Length; p++)
                            {
                                if (IsBackupAborted()) throw new OperationCanceledException();
                                string rawLn = pLines[p].Trim();
                                if (!rawLn.StartsWith("package:", StringComparison.Ordinal)) continue;
                                int eq = rawLn.LastIndexOf('=');
                                if (eq <= 8) continue;
                                string remoteApk = rawLn.Substring(8, eq - 8).Trim();
                                string pkgName = rawLn.Substring(eq + 1).Trim();
                                if (string.IsNullOrEmpty(remoteApk) || string.IsNullOrEmpty(pkgName)) continue;
                                string safePkg = SanitizeAsciiSlug(pkgName.Replace('.', '_'), 80);
                                if (string.IsNullOrEmpty(safePkg)) safePkg = "app_" + (p + 1);
                                SetBackupProgress(-1, "Dang keo APK (" + (p + 1) + "/" + pLines.Length + ")...", pkgName, -1, -1, null);
                                int rc = RunAbortableBackupCmdSoft(adbPath, "-s \"" + serial + "\" pull \"" + remoteApk + "\" \"" + Path.Combine(apkDir, safePkg + ".apk") + "\"", Path.GetDirectoryName(adbPath) ?? _toolsDir, 120000);
                                if (rc == 0) savedApks++;
                            }
                            AddBackupLog("Da sao luu " + savedApks + " file APK.");
                        }
                    }
                }
                if (!IsBackupAborted() && !IsAdbDeviceOnline(adbPath, serial))
                {
                    throw new InvalidOperationException("May Android bi mat ket noi trong luc sao luu — hay kiem tra cap USB va chay lai.");
                }
            }
            finally
            {
                statTimer.Dispose();
            }
        }

        private void ExecuteIosBackup(string iosBackupPath, string udid, string targetDir, long estimatedBytes)
        {
            string iosDataDir = Path.Combine(targetDir, "ios_data");
            Directory.CreateDirectory(iosDataDir);
            string workDir = Path.GetDirectoryName(iosBackupPath) ?? _sharedToolsDir;
            SetBackupProgress(2.0, "Dang khoi dong dich vu MobileBackup2 tren iPhone...", "Kiem tra tren iPhone neu co thong bao nhap mat ma", 0, estimatedBytes, "0 MB/s");

            long prevBytes = 0;
            long prevMs = NowUnixMs();
            System.Threading.Timer statTimer = new System.Threading.Timer(delegate(object state)
            {
                try
                {
                    if (!IsBackupBusy() || IsBackupAborted()) return;
                    long cb;
                    int cf;
                    ComputeDirStats(iosDataDir, out cb, out cf);
                    long now = NowUnixMs();
                    double dt = Math.Max(0.5, (now - prevMs) / 1000.0);
                    double mbps = Math.Max(0.0, (cb - prevBytes) / (1024.0 * 1024.0 * dt));
                    prevBytes = cb;
                    prevMs = now;
                    lock (_backupLock)
                    {
                        if (!_backup.running || _backup.aborted) return;
                        _backup.bytesDone = cb;
                        _backup.filesDone = cf;
                        _backup.speed = mbps.ToString("0.0", CultureInfo.InvariantCulture) + " MB/s";
                        _backup.updatedAtMs = now;
                    }
                }
                catch { }
            }, null, 1500, 1500);

            try
            {
                string args = "-u \"" + udid + "\" backup --full \"" + iosDataDir + "\"";
                RunStreamedIosProcess(iosBackupPath, args, workDir, "Dang sao luu toan bo iPhone (Apple MobileBackup2)...");
            }
            finally
            {
                statTimer.Dispose();
            }
        }

        private void RunStreamedIosProcess(string exePath, string args, string workDir, string defaultStage)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = exePath;
            psi.Arguments = args;
            psi.WorkingDirectory = workDir;
            psi.UseShellExecute = false;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.CreateNoWindow = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;

            StringBuilder tailErr = new StringBuilder();
            using (Process proc = Process.Start(psi))
            {
                lock (_backupLock) { _backup.activeProc = proc; }

                Action<StreamReader, bool> readCharStream = delegate(StreamReader sr, bool isErr)
                {
                    StringBuilder line = new StringBuilder();
                    int ch;
                    try
                    {
                        while ((ch = sr.Read()) != -1)
                        {
                            if (IsBackupAborted()) break;
                            char c = (char)ch;
                            if (c == '\r' || c == '\n')
                            {
                                string txt = line.ToString().Trim();
                                line.Clear();
                                if (string.IsNullOrEmpty(txt)) continue;
                                if (isErr && tailErr.Length < 4000) tailErr.AppendLine(txt);
                                Match pm = Regex.Match(txt, @"(\d{1,3}(?:\.\d+)?)%");
                                if (pm.Success)
                                {
                                    double pVal;
                                    if (double.TryParse(pm.Groups[1].Value, NumberStyles.Any, CultureInfo.InvariantCulture, out pVal))
                                    {
                                        SetBackupProgress(Math.Min(99.5, pVal), defaultStage, txt, -1, -1, null);
                                    }
                                }
                                else if (txt.IndexOf("passcode", StringComparison.OrdinalIgnoreCase) >= 0 || txt.IndexOf("password", StringComparison.OrdinalIgnoreCase) >= 0)
                                {
                                    SetBackupProgress(-1, "Hay nhap mat ma mo khoa / mat khau backup tren man hinh iPhone...", txt, -1, -1, null);
                                    AddBackupLog(txt);
                                }
                                else if (txt.Length > 3)
                                {
                                    AddBackupLog(txt);
                                }
                            }
                            else
                            {
                                if (line.Length < 512) line.Append(c);
                            }
                        }
                    }
                    catch { }
                };

                Task tOut = Task.Run(delegate() { readCharStream(proc.StandardOutput, false); });
                Task tErr = Task.Run(delegate() { readCharStream(proc.StandardError, true); });

                while (!proc.WaitForExit(300))
                {
                    if (IsBackupAborted())
                    {
                        KillBackupProcessTree(proc);
                        throw new OperationCanceledException();
                    }
                }
                try { Task.WaitAll(new[] { tOut, tErr }, 1500); } catch { }
                lock (_backupLock) { _backup.activeProc = null; }
                if (IsBackupAborted()) throw new OperationCanceledException();
                if (proc.ExitCode != 0)
                {
                    string errTxt = tailErr.ToString().Trim();
                    throw new InvalidOperationException("idevicebackup2 loi (ma " + proc.ExitCode + "): " + (string.IsNullOrEmpty(errTxt) ? "Kiem tra ket noi USB & Tin cay iPhone." : errTxt));
                }
            }
        }

        private int RunAbortableBackupCmdSoft(string exePath, string args, string workDir, int timeoutMs)
        {
            string dummy;
            return RunAbortableBackupCmdSoft(exePath, args, workDir, timeoutMs, out dummy);
        }

        private int RunAbortableBackupCmdSoft(string exePath, string args, string workDir, int timeoutMs, out string outputTail)
        {
            outputTail = "";
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = exePath;
            psi.Arguments = args;
            psi.WorkingDirectory = workDir;
            psi.UseShellExecute = false;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            psi.CreateNoWindow = true;
            psi.StandardOutputEncoding = Encoding.UTF8;
            psi.StandardErrorEncoding = Encoding.UTF8;

            using (Process proc = Process.Start(psi))
            {
                lock (_backupLock) { _backup.activeProc = proc; }
                Task<string> tOut = proc.StandardOutput.ReadToEndAsync();
                Task<string> tErr = proc.StandardError.ReadToEndAsync();
                DateTime start = DateTime.UtcNow;
                while (!proc.WaitForExit(250))
                {
                    if (IsBackupAborted())
                    {
                        KillBackupProcessTree(proc);
                        throw new OperationCanceledException();
                    }
                    if ((DateTime.UtcNow - start).TotalMilliseconds > timeoutMs)
                    {
                        KillBackupProcessTree(proc);
                        throw new TimeoutException("Qua thoi gian thuc thi lenh: " + Path.GetFileName(exePath));
                    }
                }
                lock (_backupLock) { _backup.activeProc = null; }
                try { tOut.Wait(400); } catch { }
                try { tErr.Wait(400); } catch { }
                try
                {
                    string combined = ((tErr.IsCompleted ? tErr.Result : "") + "\n" + (tOut.IsCompleted ? tOut.Result : "")).Trim();
                    string[] lines = combined.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                    if (lines.Length > 0)
                    {
                        string last = lines[lines.Length - 1].Trim();
                        outputTail = last.Length > 260 ? last.Substring(0, 260) : last;
                    }
                }
                catch { }
                return proc.ExitCode;
            }
        }

        private void RunAbortableBackupCmd(string exePath, string args, string workDir, int timeoutMs)
        {
            string tail;
            int rc = RunAbortableBackupCmdSoft(exePath, args, workDir, timeoutMs, out tail);
            if (rc != 0 && !IsBackupAborted())
            {
                if (!string.IsNullOrEmpty(tail)) AddBackupLog("[" + Path.GetFileName(exePath) + "] " + tail);
                throw new InvalidOperationException(Path.GetFileName(exePath) + " bao loi (ma " + rc + ")" + (string.IsNullOrEmpty(tail) ? "." : (": " + tail)));
            }
        }

        private Dictionary<string, object> StartRestoreJob(Dictionary<string, object> body)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            if (IsAnyJobBusy())
            {
                res["ok"] = false;
                res["error"] = "Dang co tien trinh khac dang chay.";
                return res;
            }

            string backupId = GetStr(body, "backupId").Trim();
            string platform = GetStr(body, "platform").Trim().ToLowerInvariant();
            string deviceId = GetStr(body, "deviceId").Trim();
            List<string> categories = GetStrList(body, "categories");

            string err;
            string bDir = ResolveSafeBackupDir(backupId, out err);
            if (string.IsNullOrEmpty(bDir))
            {
                res["ok"] = false;
                res["error"] = err;
                return res;
            }
            string metaPath = Path.Combine(bDir, "tt-backup-meta.json");
            if (!File.Exists(metaPath))
            {
                res["ok"] = false;
                res["error"] = "Thu muc nay thieu tt-backup-meta.json.";
                return res;
            }
            Dictionary<string, object> meta = null;
            try
            {
                meta = _json.DeserializeObject(File.ReadAllText(metaPath, Encoding.UTF8)) as Dictionary<string, object>;
            }
            catch { }
            if (meta == null)
            {
                res["ok"] = false;
                res["error"] = "Khong doc duoc thong tin ban sao luu.";
                return res;
            }
            if (string.Equals(GetStr(meta, "status"), "incomplete", StringComparison.OrdinalIgnoreCase))
            {
                res["ok"] = false;
                res["error"] = "Ban sao luu nay chua hoan tat (bi loi/dut giua chung) — khong the khoi phuc de tranh mat du lieu.";
                return res;
            }
            string metaPlat = GetStr(meta, "platform").ToLowerInvariant();
            if (string.IsNullOrEmpty(platform)) platform = metaPlat;
            if (platform != metaPlat)
            {
                res["ok"] = false;
                res["error"] = "Ban sao luu la " + metaPlat + ", khong the khoi phuc sang " + platform + ".";
                return res;
            }
            if (string.IsNullOrEmpty(deviceId))
            {
                res["ok"] = false;
                res["error"] = "Chua chon thiet bi dich dang cam cap USB.";
                return res;
            }

            ToolPaths tp = LocateTools();
            if (platform == "android" && (string.IsNullOrEmpty(tp.adbPath) || !File.Exists(tp.adbPath)))
            {
                res["ok"] = false;
                res["error"] = "Chua co ADB tren may tinh.";
                return res;
            }
            if (platform == "ios" && (string.IsNullOrEmpty(tp.iosBackupPath) || !File.Exists(tp.iosBackupPath)))
            {
                res["ok"] = false;
                res["error"] = "Chua co idevicebackup2 tren may tinh.";
                return res;
            }

            long totalMetaBytes = GetLong(meta, "totalBytes", 0);
            long nowMs = NowUnixMs();
            lock (_backupLock)
            {
                _backup = new BackupJobState();
                _backup.running = true;
                _backup.mode = "restore";
                _backup.platform = platform;
                _backup.backupId = backupId;
                _backup.targetDir = bDir;
                _backup.deviceName = GetStr(meta, "deviceName");
                _backup.model = GetStr(meta, "model");
                _backup.serial = deviceId;
                _backup.bytesTotal = totalMetaBytes;
                _backup.startedAtMs = nowMs;
                _backup.updatedAtMs = nowMs;
                _backup.stageMsg = "Dang chuan bi khoi phuc...";
                _backup.detail = backupId;
                _backup.meta = meta;
            }
            AddBackupLog("Bat dau KHOI PHUC [" + platform.ToUpperInvariant() + "] " + backupId + " -> " + deviceId);

            Task.Run(delegate()
            {
                try
                {
                    if (platform == "android")
                    {
                        ExecuteAndroidRestore(tp.adbPath, deviceId, bDir, categories.Count > 0 ? categories : GetStrList(meta, "categories"));
                    }
                    else
                    {
                        ExecuteIosRestore(tp.iosBackupPath, deviceId, bDir);
                    }

                    lock (_backupLock)
                    {
                        _backup.running = false;
                        _backup.done = true;
                        _backup.ok = true;
                        _backup.pct = 100;
                        _backup.pctExact = 100;
                        _backup.bytesDone = _backup.bytesTotal;
                        _backup.speed = "0 MB/s";
                        _backup.stageMsg = "Khoi phuc du lieu thanh cong (100%)";
                        _backup.detail = platform == "ios" ? "iPhone dang khoi dong lai de hoan tat." : "Da cap nhat lai Thu vien anh tren may.";
                        _backup.finishedAtMs = NowUnixMs();
                        _backup.updatedAtMs = _backup.finishedAtMs;
                    }
                    AddBackupLog("HOAN TAT khoi phuc du lieu!");
                }
                catch (OperationCanceledException)
                {
                    lock (_backupLock)
                    {
                        _backup.running = false;
                        _backup.done = true;
                        _backup.ok = false;
                        _backup.aborted = true;
                        _backup.speed = "0 MB/s";
                        _backup.stageMsg = "Da dung khoi phuc theo yeu cau";
                        _backup.error = "Da dung theo yeu cau nguoi dung.";
                        _backup.finishedAtMs = NowUnixMs();
                        _backup.updatedAtMs = _backup.finishedAtMs;
                    }
                    AddBackupLog("Da dung khoi phuc.");
                }
                catch (Exception ex)
                {
                    lock (_backupLock)
                    {
                        _backup.running = false;
                        _backup.done = true;
                        _backup.ok = false;
                        _backup.speed = "0 MB/s";
                        _backup.stageMsg = "Khoi phuc chua hoan tat";
                        _backup.error = ex.Message;
                        _backup.finishedAtMs = NowUnixMs();
                        _backup.updatedAtMs = _backup.finishedAtMs;
                    }
                    AddBackupLog("[LOI] " + ex.Message);
                }
                finally
                {
                    lock (_backupLock) { _backup.activeProc = null; }
                }
            });

            res["ok"] = true;
            res["backupId"] = backupId;
            return res;
        }

        private void ExecuteAndroidRestore(string adbPath, string serial, string bDir, List<string> categories)
        {
            if (!IsAdbDeviceOnline(adbPath, serial))
            {
                throw new InvalidOperationException("Mat ket noi voi may Android dich — hay kiem tra cap USB va Go loi USB.");
            }
            Dictionary<string, string[]> folderMap = new Dictionary<string, string[]>();
            folderMap["photos"] = new[] { "DCIM", "Pictures" };
            folderMap["videos"] = new[] { "Movies" };
            folderMap["downloads"] = new[] { "Download" };
            folderMap["documents"] = new[] { "Documents" };
            folderMap["audio"] = new[] { "Music", "Recordings", "Record", "Sounds", "MIUI/sound_recorder", "Podcasts" };
            folderMap["zalo_media"] = new[] { "Zalo", "Android/media/com.zing.zalo", "Android/media/com.whatsapp", "Android/media/com.facebook.orca" };

            string sdSrc = Path.Combine(bDir, "sdcard");
            string adbDir = Path.GetDirectoryName(adbPath) ?? _toolsDir;

            // Kiem tra bo nho trong tren dien thoai
            string dfOut = RunCmd(adbPath, "-s \"" + serial + "\" shell \"df -k /sdcard 2>/dev/null | tail -n 1\"", 3000);
            Match dfM = Regex.Match(dfOut ?? "", @"(\d+)\s+(\d+)\s+(\d+)\s+\d+%");
            if (dfM.Success)
            {
                long freeKb;
                if (long.TryParse(dfM.Groups[3].Value, out freeKb))
                {
                    long phoneFree = freeKb * 1024L;
                    long needBytes = 0;
                    for (int ci = 0; ci < categories.Count; ci++)
                    {
                        string ck = categories[ci];
                        long cb = 0; int cf = 0;
                        if (folderMap.ContainsKey(ck))
                        {
                            string[] rr = folderMap[ck];
                            for (int ri = 0; ri < rr.Length; ri++)
                            {
                                string ld = Path.Combine(sdSrc, rr[ri].Replace('/', '\\'));
                                if (Directory.Exists(ld)) { ComputeDirStats(ld, out cb, out cf); needBytes += cb; }
                            }
                        }
                        else if (ck == "contacts_vcf" || ck == "apks")
                        {
                            string ld = Path.Combine(bDir, ck);
                            if (Directory.Exists(ld)) { ComputeDirStats(ld, out cb, out cf); needBytes += cb; }
                        }
                    }
                    if (phoneFree > 0 && phoneFree < needBytes)
                    {
                        throw new InvalidOperationException("Bo nho dien thoai khong du trong de khoi phuc toan bo.");
                    }
                }
            }

            int totalSteps = Math.Max(1, categories.Count);
            for (int cIdx = 0; cIdx < categories.Count; cIdx++)
            {
                if (IsBackupAborted()) throw new OperationCanceledException();
                string cat = categories[cIdx];
                double basePct = (cIdx * 90.0) / totalSteps;

                if (folderMap.ContainsKey(cat) && Directory.Exists(sdSrc))
                {
                    string[] rels = folderMap[cat];
                    for (int r = 0; r < rels.Length; r++)
                    {
                        if (IsBackupAborted()) throw new OperationCanceledException();
                        string rel = rels[r];
                        string relWin = rel.Replace('/', '\\');
                        string localDir = Path.Combine(sdSrc, relWin);
                        if (!Directory.Exists(localDir)) continue;
                        string parentRelUnix = rel.Contains("/") ? rel.Substring(0, rel.LastIndexOf('/')) : "";
                        string remoteParent = string.IsNullOrEmpty(parentRelUnix) ? "/sdcard/" : ("/sdcard/" + parentRelUnix + "/");
                        string remoteFull = "/sdcard/" + rel;

                        SetBackupProgress(basePct, "Dang chep tra " + rel + "...", "ADB push -> " + remoteFull, -1, -1, null);
                        RunCmd(adbPath, "-s \"" + serial + "\" shell \"mkdir -p '" + remoteParent.TrimEnd('/') + "'\"", 3000);
                        RunAbortableBackupCmd(adbPath, "-s \"" + serial + "\" push \"" + localDir + "\" \"" + remoteParent + "\"", adbDir, 3600000);
                        AddBackupLog("Da chep tra " + remoteFull);
                    }
                }
                else if (cat == "contacts_vcf")
                {
                    string vcfDir = Path.Combine(bDir, "contacts_vcf");
                    if (Directory.Exists(vcfDir))
                    {
                        string[] vcfs = Directory.GetFiles(vcfDir, "*.vcf");
                        if (vcfs.Length > 0)
                        {
                            RunCmd(adbPath, "-s \"" + serial + "\" shell \"mkdir -p '/sdcard/Download/TT_Restored_Contacts'\"", 3000);
                            for (int v = 0; v < vcfs.Length; v++)
                            {
                                if (IsBackupAborted()) throw new OperationCanceledException();
                                SetBackupProgress(basePct, "Dang chep danh ba .vcf...", Path.GetFileName(vcfs[v]), -1, -1, null);
                                RunAbortableBackupCmd(adbPath, "-s \"" + serial + "\" push \"" + vcfs[v] + "\" \"/sdcard/Download/TT_Restored_Contacts/" + Path.GetFileName(vcfs[v]) + "\"", adbDir, 60000);
                            }
                            AddBackupLog("Da chep " + vcfs.Length + " file danh ba vao /sdcard/Download/TT_Restored_Contacts/");
                        }
                    }
                }
                else if (cat == "apks")
                {
                    string apkDir = Path.Combine(bDir, "apks");
                    if (Directory.Exists(apkDir))
                    {
                        string[] apks = Directory.GetFiles(apkDir, "*.apk");
                        for (int a = 0; a < apks.Length; a++)
                        {
                            if (IsBackupAborted()) throw new OperationCanceledException();
                            SetBackupProgress(basePct, "Dang cai lai APK (" + (a + 1) + "/" + apks.Length + ")...", Path.GetFileName(apks[a]), -1, -1, null);
                            RunAbortableBackupCmdSoft(adbPath, "-s \"" + serial + "\" install -r \"" + apks[a] + "\"", adbDir, 180000);
                        }
                        AddBackupLog("Da cai lai cac file APK (" + apks.Length + ").");
                    }
                }
            }

            SetBackupProgress(96.0, "Dang quet lai Thu vien anh tren dien thoai...", "MediaScanner", -1, -1, null);
            RunCmd(adbPath, "-s \"" + serial + "\" shell \"content call --uri content://media/ --method scan_volume --arg external_primary\"", 8000);
        }

        private void ExecuteIosRestore(string iosBackupPath, string targetUdid, string bDir)
        {
            string iosDataDir = Path.Combine(bDir, "ios_data");
            if (!Directory.Exists(iosDataDir))
            {
                throw new InvalidOperationException("Khong tim thay thu muc du lieu iOS trong ban sao luu.");
            }
            string sourceUdid = "";
            try
            {
                string[] subDirs = Directory.GetDirectories(iosDataDir);
                for (int i = 0; i < subDirs.Length; i++)
                {
                    if (File.Exists(Path.Combine(subDirs[i], "Manifest.db")) || File.Exists(Path.Combine(subDirs[i], "Info.plist")))
                    {
                        sourceUdid = Path.GetFileName(subDirs[i]);
                        break;
                    }
                }
            }
            catch { }

            string srcOpt = (!string.IsNullOrEmpty(sourceUdid) && !string.Equals(sourceUdid, targetUdid, StringComparison.OrdinalIgnoreCase))
                ? ("-s \"" + sourceUdid + "\" ")
                : "";
            string args = "-u \"" + targetUdid + "\" " + srcOpt + "restore --system --settings --copy \"" + iosDataDir + "\"";
            string workDir = Path.GetDirectoryName(iosBackupPath) ?? _sharedToolsDir;
            SetBackupProgress(2.0, "Dang khoi phuc du lieu sang iPhone...", "Tat Find My iPhone neu may yeu cau", 0, -1, null);
            RunStreamedIosProcess(iosBackupPath, args, workDir, "Dang khoi phuc iPhone (Apple MobileBackup2)...");
        }

        private Dictionary<string, object> GetBackupStatus()
        {
            lock (_backupLock)
            {
                Dictionary<string, object> res = new Dictionary<string, object>();
                res["running"] = _backup.running;
                res["done"] = _backup.done;
                res["ok"] = _backup.ok;
                res["aborted"] = _backup.aborted;
                res["mode"] = _backup.mode;
                res["platform"] = _backup.platform;
                res["backupId"] = _backup.backupId;
                res["targetDir"] = _backup.targetDir;
                res["deviceName"] = _backup.deviceName;
                res["model"] = _backup.model;
                res["serial"] = _backup.serial;
                res["stageMsg"] = _backup.stageMsg;
                res["detail"] = _backup.detail;
                res["error"] = _backup.error;
                res["pct"] = _backup.pct;
                res["pctExact"] = _backup.pctExact;
                res["bytesDone"] = _backup.bytesDone;
                res["bytesTotal"] = _backup.bytesTotal;
                res["speed"] = _backup.speed;
                res["filesDone"] = _backup.filesDone;
                res["filesTotal"] = _backup.filesTotal;
                res["startedAtMs"] = _backup.startedAtMs;
                res["finishedAtMs"] = _backup.finishedAtMs;
                res["updatedAtMs"] = _backup.updatedAtMs;
                res["logs"] = _backup.logs.ToArray();
                res["meta"] = _backup.meta;
                return res;
            }
        }

        private Dictionary<string, object> AbortBackupJob()
        {
            Process proc = null;
            lock (_backupLock)
            {
                _backup.aborted = true;
                proc = _backup.activeProc;
            }
            if (proc != null) KillBackupProcessTree(proc);
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            return res;
        }

        private Dictionary<string, object> ClearBackupState()
        {
            bool cleared = false;
            lock (_backupLock)
            {
                if (!_backup.running)
                {
                    _backup = new BackupJobState();
                    cleared = true;
                }
            }
            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["cleared"] = cleared;
            return res;
        }

        private Dictionary<string, object> ListBackups()
        {
            long freeBytes, totalBytes;
            GetDriveSpace(_backupRootDir, out freeBytes, out totalBytes);
            List<Dictionary<string, object>> items = new List<Dictionary<string, object>>();
            long totalVaultBytes = 0;
            int oldCount = 0;
            long nowMs = NowUnixMs();

            if (Directory.Exists(_backupRootDir))
            {
                string[] dirs = new string[0];
                try { dirs = Directory.GetDirectories(_backupRootDir); } catch { }
                for (int i = 0; i < dirs.Length; i++)
                {
                    string metaPath = Path.Combine(dirs[i], "tt-backup-meta.json");
                    if (!File.Exists(metaPath)) continue;
                    try
                    {
                        Dictionary<string, object> meta = _json.DeserializeObject(File.ReadAllText(metaPath, Encoding.UTF8)) as Dictionary<string, object>;
                        if (meta == null) continue;
                        string folderName = Path.GetFileName(dirs[i]);
                        meta["id"] = folderName;
                        meta["path"] = dirs[i];
                        long tb = GetLong(meta, "totalBytes", 0);
                        long cMs = GetLong(meta, "createdAtMs", 0);
                        if (cMs <= 0)
                        {
                            DateTime dt = Directory.GetCreationTimeUtc(dirs[i]);
                            cMs = (long)(dt - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalMilliseconds;
                            meta["createdAtMs"] = cMs;
                        }
                        int ageDays = (int)Math.Max(0, Math.Floor((nowMs - cMs) / 86400000.0));
                        bool isOld = ageDays >= _backupRetentionDays;
                        meta["ageDays"] = ageDays;
                        meta["isOld"] = isOld;
                        totalVaultBytes += Math.Max(0, tb);
                        if (isOld) oldCount++;
                        items.Add(meta);
                    }
                    catch { }
                }
            }

            items.Sort(delegate(Dictionary<string, object> a, Dictionary<string, object> b)
            {
                long ma = GetLong(a, "createdAtMs", 0);
                long mb = GetLong(b, "createdAtMs", 0);
                return mb.CompareTo(ma);
            });

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["rootDir"] = _backupRootDir;
            res["retentionDays"] = _backupRetentionDays;
            res["driveFreeBytes"] = freeBytes;
            res["driveTotalBytes"] = totalBytes;
            res["totalVaultBytes"] = totalVaultBytes;
            res["oldCount"] = oldCount;
            res["items"] = items.ToArray();
            return res;
        }

        private Dictionary<string, object> UpdateBackupMeta(Dictionary<string, object> body)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            string backupId = GetStr(body, "backupId").Trim();
            string err;
            string bDir = ResolveSafeBackupDir(backupId, out err);
            if (string.IsNullOrEmpty(bDir))
            {
                res["ok"] = false;
                res["error"] = err;
                return res;
            }
            string metaPath = Path.Combine(bDir, "tt-backup-meta.json");
            if (!File.Exists(metaPath))
            {
                res["ok"] = false;
                res["error"] = "Khong tim thay tep tt-backup-meta.json.";
                return res;
            }
            try
            {
                Dictionary<string, object> meta = _json.DeserializeObject(File.ReadAllText(metaPath, Encoding.UTF8)) as Dictionary<string, object>;
                if (meta == null) throw new InvalidOperationException("Meta khong hop le.");
                if (body != null && body.ContainsKey("ticketId")) meta["ticketId"] = GetStr(body, "ticketId").Trim();
                if (body != null && body.ContainsKey("customerName")) meta["customerName"] = GetStr(body, "customerName").Trim();
                if (body != null && body.ContainsKey("note")) meta["note"] = GetStr(body, "note").Trim();
                meta["updatedAtMs"] = NowUnixMs();
                File.WriteAllText(metaPath, _json.Serialize(meta), new UTF8Encoding(false));
                res["ok"] = true;
                res["meta"] = meta;
            }
            catch (Exception ex)
            {
                res["ok"] = false;
                res["error"] = ex.Message;
            }
            return res;
        }

        private Dictionary<string, object> OpenBackupFolder(string backupId)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            string target = _backupRootDir;
            if (!string.IsNullOrWhiteSpace(backupId))
            {
                string err;
                string resolved = ResolveSafeBackupDir(backupId, out err);
                if (string.IsNullOrEmpty(resolved))
                {
                    res["ok"] = false;
                    res["error"] = err;
                    return res;
                }
                target = resolved;
            }
            else
            {
                try { if (!Directory.Exists(target)) Directory.CreateDirectory(target); } catch { }
            }
            try { Process.Start("explorer.exe", "\"" + target + "\""); } catch { }
            res["ok"] = true;
            res["path"] = target;
            return res;
        }

        private Dictionary<string, object> DeleteBackupFolder(string backupId)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            lock (_backupLock)
            {
                if (_backup.running && string.Equals(_backup.backupId, (backupId ?? "").Trim(), StringComparison.OrdinalIgnoreCase))
                {
                    res["ok"] = false;
                    res["error"] = "Ban sao luu nay dang chay, khong the xoa.";
                    return res;
                }
            }
            string err;
            string resolved = ResolveSafeBackupDir(backupId, out err);
            if (string.IsNullOrEmpty(resolved))
            {
                res["ok"] = false;
                res["error"] = err;
                return res;
            }
            string metaPath = Path.Combine(resolved, "tt-backup-meta.json");
            if (!File.Exists(metaPath))
            {
                res["ok"] = false;
                res["error"] = "Thu muc khong chua tt-backup-meta.json — tu choi xoa de bao ve du lieu.";
                return res;
            }
            try
            {
                Directory.Delete(resolved, true);
                res["ok"] = true;
                res["deleted"] = backupId;
            }
            catch (Exception ex)
            {
                res["ok"] = false;
                res["error"] = "Khong xoa duoc thu muc: " + ex.Message;
            }
            return res;
        }
    }
}
'@

Add-Type -TypeDefinition $csharpSource -ReferencedAssemblies @(
  'System.dll',
  'System.Core.dll',
  'System.Management.dll',
  'System.Web.Extensions.dll',
  'System.Windows.Forms.dll',
  'System.Drawing.dll',
  'System.Xml.dll',
  'System.IO.Compression.dll',
  'System.IO.Compression.FileSystem.dll',
  'System.Numerics.dll'
)

$srv = New-Object TTMobileBridge.BridgeServer($Port, $baseDir)
try {
  if ($NoTray) {
    $srv.StartBlocking()
  } else {
    $srv.RunWithTray()
  }
} finally {
  $srv.Stop()
}
