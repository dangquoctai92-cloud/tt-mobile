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
using System.Net.Sockets;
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
                        ? (FindPrefix(targetDir, "CSC_") != null || FindPrefix(targetDir, "HOME_CSC_") != null)
                        : (FindPrefix(targetDir, "HOME_CSC_") != null || FindPrefix(targetDir, "CSC_") != null);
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
        private readonly object _setupLock = new object();
        private bool _setupRunning = false;
        private string _setupStatus = "idle";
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
            _logPath = Path.Combine(baseDir, "bridge.log");
            string prof = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            _downloadsDir = string.IsNullOrEmpty(prof) ? _fwDir : Path.Combine(prof, "Downloads");
            _json.MaxJsonLength = 8 * 1024 * 1024;
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | SecurityProtocolType.Tls11 | SecurityProtocolType.Tls;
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
            LogLine("[OK] Bridge PC v2.2.2 dang lang nghe tai: http://127.0.0.1:" + _port);
            LogLine("     Thu muc Firmware : " + _fwDir);
            LogLine("     Thu muc giai nen : " + _workDir);
            LogLine("     Thu muc Downloads: " + _downloadsDir);
            LogLine("     Driver Samsung   : " + (hasSamDrv ? "Da cai (" + Convert.ToString(drvs["samsungDetail"]) + ")" : "Chua cai (bam Tai Driver tren Web)"));
            LogLine("     Cong cu ADB      : " + (string.IsNullOrEmpty(tp.adbPath) ? "Chua co (bam 'Cai tu dong ADB' tren Web)" : tp.adbPath));
            LogLine("     Loi nap & Tai FW : Tich hop san (Odin/Loke + Smart FUS)");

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
            Icon ic = null;
            try { ic = CreateTrayIcon(); } catch { }
            tray.Icon = ic != null ? ic : SystemIcons.Application;
            tray.Text = "T&T Mobile Bridge PC v2.2.2 (127.0.0.1:" + _port + ")";

            ContextMenu menu = new ContextMenu();
            MenuItem hdr = new MenuItem("T&T Mobile Bridge PC v2.2.2 (\u0110ang ch\u1ea1y ng\u1ea7m)");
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
            return tp;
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
                    int read = ns.Read(buf, 0, buf.Length);
                    if (read <= 0) return;

                    string rawHead = Encoding.UTF8.GetString(buf, 0, read);
                    int headerEnd = rawHead.IndexOf("\r\n\r\n", StringComparison.Ordinal);
                    if (headerEnd < 0) headerEnd = read;

                    string headText = Encoding.UTF8.GetString(buf, 0, Math.Min(read, headerEnd));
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
                    if (contentLength > 0 && headerEnd + 4 <= read)
                    {
                        int headerByteLen = Encoding.UTF8.GetByteCount(rawHead.Substring(0, headerEnd)) + 4;
                        MemoryStream msBody = new MemoryStream();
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
                return BuildHealth();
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
            if (path == "/api/tools/setup-adb" && method == "POST")
            {
                return StartSetupAdb();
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

        private bool HasDriverStoreMatch(string[] prefixes)
        {
            try
            {
                string repoDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), @"System32\DriverStore\FileRepository");
                if (!Directory.Exists(repoDir)) return false;
                string[] dirs = Directory.GetDirectories(repoDir);
                for (int i = 0; i < dirs.Length; i++)
                {
                    string dn = Path.GetFileName(dirs[i]).ToLowerInvariant();
                    for (int j = 0; j < prefixes.Length; j++)
                    {
                        if (dn.StartsWith(prefixes[j], StringComparison.OrdinalIgnoreCase)) return true;
                    }
                }
            }
            catch { }
            return false;
        }

        private Dictionary<string, object> DetectDrivers()
        {
            bool samsungUsb = false;
            string samsungDetail = "";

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
            }
            catch { }

            if (!samsungUsb)
            {
                string[] regPaths = new[] {
                    @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
                    @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
                };
                for (int rp = 0; rp < regPaths.Length && !samsungUsb; rp++)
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
                                        if (dn.IndexOf("samsung", StringComparison.OrdinalIgnoreCase) >= 0 &&
                                            dn.IndexOf("usb", StringComparison.OrdinalIgnoreCase) >= 0)
                                        {
                                            string ver = Convert.ToString(sk.GetValue("DisplayVersion") ?? "").Trim();
                                            samsungUsb = true;
                                            samsungDetail = string.IsNullOrEmpty(ver) ? dn : ("v" + ver);
                                            break;
                                        }
                                    }
                                }
                                catch { }
                            }
                        }
                    }
                    catch { }
                }
            }

            if (!samsungUsb && HasDriverStoreMatch(new[] { "ssudmdm", "ssudbus" }))
            {
                samsungUsb = true;
                samsungDetail = "Windows DriverStore (ssud)";
            }

            Dictionary<string, object> d = new Dictionary<string, object>();
            d["samsungUsb"] = samsungUsb;
            d["samsungDetail"] = samsungDetail;
            d["qualcomm9008"] = HasDriverStoreMatch(new[] { "qcusbser", "qcdiag" });
            d["mtk"] = HasDriverStoreMatch(new[] { "mtk", "mediatek", "usb2ser" });
            return d;
        }

        private Dictionary<string, object> BuildHealth()
        {
            ToolPaths tp = LocateTools();
            Dictionary<string, object> tools = new Dictionary<string, object>();
            tools["adb"] = !string.IsNullOrEmpty(tp.adbPath);
            tools["fastboot"] = !string.IsNullOrEmpty(tp.fastbootPath);
            tools["odin"] = true;
            tools["odinBuiltin"] = true;
            tools["odinEngine"] = "Odin/Loke v3/v4 (Native C#)";
            tools["adbPath"] = tp.adbPath;
            tools["sharedToolsDir"] = _sharedToolsDir;
            tools["fusDirect"] = true;
            tools["odinPath"] = "Tich hop san (Odin/Loke Native)";
            tools["setupStatus"] = _setupStatus;

            Dictionary<string, object> res = new Dictionary<string, object>();
            res["ok"] = true;
            res["name"] = "T&T Mobile Bridge PC";
            res["version"] = "2.2.2";
            res["port"] = _port;
            res["platform"] = "windows";
            res["firmwareDir"] = _fwDir;
            res["downloadsDir"] = _downloadsDir;
            res["tools"] = tools;
            res["drivers"] = DetectDrivers();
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
                using (Process p = Process.Start(psi))
                {
                    string outTxt = p.StandardOutput.ReadToEnd();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                    }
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
                    Task<string> errTask = p.StandardError.ReadToEndAsync();
                    string outTxt = p.StandardOutput.ReadToEnd();
                    if (!p.WaitForExit(timeoutMs))
                    {
                        try { p.Kill(); } catch { }
                    }
                    string errTxt = "";
                    try { if (errTask.Wait(400)) errTxt = errTask.Result; } catch { }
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
                    string propsRaw = RunCmd(tp.adbPath, "-s " + adbSerial + " shell \"getprop ro.boot.flash.locked; echo '@@'; getprop ro.boot.verifiedbootstate; echo '@@'; getprop sys.oem_unlock_allowed; echo '@@'; getprop ro.oem_unlock_supported; echo '@@'; getprop ro.boot.warranty_bit; echo '@@'; getprop ro.boot.kg.status; echo '@@'; getprop ro.product.model; echo '@@'; getprop ro.product.manufacturer\"", 3500);
                    string[] segs = propsRaw.Split(new[] { "@@" }, StringSplitOptions.None);
                    string flashLocked = segs.Length > 0 ? segs[0].Trim() : "";
                    string verified = segs.Length > 1 ? segs[1].Trim().ToLowerInvariant() : "";
                    string oemAllowedStr = segs.Length > 2 ? segs[2].Trim() : "";
                    string oemSuppStr = segs.Length > 3 ? segs[3].Trim() : "";
                    string warrantyBit = segs.Length > 4 ? segs[4].Trim() : "";
                    string kgStatus = segs.Length > 5 ? segs[5].Trim() : "";
                    string model = segs.Length > 6 ? segs[6].Trim() : "";
                    string mfg = segs.Length > 7 ? segs[7].Trim() : "";

                    string st = "unknown";
                    if (flashLocked == "0" || verified == "orange") st = "unlocked";
                    else if (flashLocked == "1" || verified == "green") st = "locked";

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
                                    RunCmdCombined(tp.fastbootPath, "getvar product", 2500);
                    Match mUnl = Regex.Match(fbInfo, @"(?:unlocked|Device unlocked)\s*:\s*(yes|true|no|false)", RegexOptions.IgnoreCase);
                    Match mProd = Regex.Match(fbInfo, @"product\s*:\s*(\S+)", RegexOptions.IgnoreCase);

                    res["connected"] = true;
                    res["channel"] = "fastboot";
                    if (mProd.Success) res["model"] = mProd.Groups[1].Value.Trim();

                    if (mUnl.Success)
                    {
                        string v = mUnl.Groups[1].Value.ToLowerInvariant();
                        bool isUnl = (v == "yes" || v == "true");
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
                ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                    "SELECT Name, DeviceID, PNPClass FROM Win32_PnPEntity WHERE DeviceID LIKE '%VID_04E8%' AND Status='OK'"
                );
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
            catch { }

            return res;
        }

        private void FindSamsungComPorts(out string downloadCom, out string modemCom)
        {
            downloadCom = "";
            modemCom = "";
            try
            {
                ManagementObjectSearcher s1 = new ManagementObjectSearcher("SELECT AttachedTo, PNPDeviceID, Name FROM Win32_POTSModem WHERE Status='OK'");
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
            catch { }

            if (!string.IsNullOrEmpty(downloadCom)) return;
            try
            {
                ManagementObjectSearcher s2 = new ManagementObjectSearcher("SELECT DeviceID, PNPDeviceID, Name FROM Win32_SerialPort WHERE Status='OK'");
                foreach (ManagementObject o in s2.Get())
                {
                    string com = Convert.ToString(o["DeviceID"] ?? "").Trim().ToUpperInvariant();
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
                ManagementObjectSearcher searcher = new ManagementObjectSearcher(
                    "SELECT Name, DeviceID, PNPClass FROM Win32_PnPEntity WHERE DeviceID LIKE '%VID_04E8%' AND Status='OK'"
                );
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
                string[] dlLines = devList.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                for (int i = 0; i < dlLines.Length; i++)
                {
                    string ln = dlLines[i].Trim();
                    if (ln.StartsWith("List of devices", StringComparison.OrdinalIgnoreCase)) continue;
                    Match mDev = Regex.Match(ln, @"^(\S+)\s+device\b(.*)$");
                    if (mDev.Success)
                    {
                        adbSerial = mDev.Groups[1].Value;
                        Match mMod = Regex.Match(mDev.Groups[2].Value, @"model:(\S+)");
                        if (mMod.Success) adbModelProp = mMod.Groups[1].Value;
                        break;
                    }
                }

                if (!string.IsNullOrEmpty(adbSerial))
                {
                    res["connected"] = true;
                    res["adbReady"] = true;
                    res["serial"] = adbSerial;
                    if (!res.ContainsKey("imei") || string.IsNullOrEmpty(Convert.ToString(res["imei"])))
                        res["imei"] = adbSerial;

                    string props = RunCmd(tp.adbPath, "-s " + adbSerial + " shell \"getprop ro.product.model; getprop ro.csc.sales_code; getprop ril.sales_code; getprop ro.bootloader; getprop ro.build.version.release; dumpsys battery\"", 3500);
                    string[] pl = props.Split(new[] { '\r', '\n' }, StringSplitOptions.None);
                    if (pl.Length >= 1 && !string.IsNullOrWhiteSpace(pl[0]))
                    {
                        string mCode = NormalizeModel(pl[0]);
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
                    Match mBat = Regex.Match(props, @"level:\s*(\d+)");
                    if (mBat.Success) res["bat"] = mBat.Groups[1].Value + "%";

                    if (!res.ContainsKey("port")) res["port"] = "ADB (" + adbSerial + ")";
                    if (!(bool)res["inDownloadMode"]) res["mode"] = "ADB + MTP Ready";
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
            if (!rawName.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)) rawName += ".zip";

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
                        dlg.Title = "Chon noi luu tru Firmware Samsung";
                        dlg.Filter = "Firmware Samsung (*.zip)|*.zip|Tat ca file (*.*)|*.*";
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
            res["dir"] = dir;
            res["name"] = Path.GetFileName(chosenPath);
            return res;
        }

        private Dictionary<string, object> RunDeviceAction(string action)
        {
            Dictionary<string, object> res = new Dictionary<string, object>();
            ToolPaths tp = LocateTools();
            if (string.IsNullOrEmpty(tp.adbPath))
            {
                res["ok"] = false;
                res["error"] = "Chua co adb.exe trong Bridge PC. Hay bam 'Cai tu dong ADB / Fastboot'.";
                return res;
            }
            string args = "";
            if (action == "reboot-download") args = "reboot download";
            else if (action == "reboot-fastboot") args = "reboot bootloader";
            else if (action == "reboot-system") args = "reboot";
            else if (action == "check-bootloader") return CheckBootloader();
            else if (action == "info" || action == "scan")
            {
                return DetectSamsung();
            }
            else
            {
                res["ok"] = false;
                res["error"] = "Lenh khong ho tro: " + action;
                return res;
            }
            string outTxt = RunCmd(tp.adbPath, args, 5000);
            res["ok"] = true;
            res["action"] = action;
            res["output"] = outTxt.Trim();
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
            string model = NormalizeModel(GetStr(body, "model"));
            string build = GetStr(body, "build");
            string dataMode = GetStr(body, "dataMode");
            string localPath = GetStr(body, "localPath");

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
                        AddFlashLog("Dang tu dong khoi dong dien thoai vao Download Mode qua ADB...");
                        SetFlashProgress(1, 0, 16, "—", "Dang chuyen may vao Download Mode (ADB)...");
                        RunCmd(tp.adbPath, "reboot download", 4000);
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
                string cscFile = dataMode == "wipe"
                    ? (FindTarPrefix(targetWork, "CSC_") ?? FindTarPrefix(targetWork, "HOME_CSC_"))
                    : (FindTarPrefix(targetWork, "HOME_CSC_") ?? FindTarPrefix(targetWork, "CSC_"));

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
                    FailDirectDownload("Khong lay duoc ma phien ban FOTA cho " + model + "/" + csc + ". Thu link SamFW du phong!");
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
                    FailDirectDownload("May chu Samsung FUS tra ma " + (string.IsNullOrEmpty(status) ? "khong ro" : status) + ". Thu tai qua SamFW du phong!");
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
  'System.IO.Compression.FileSystem.dll'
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
