#Requires -Version 5.1
<#
.SYNOPSIS
    Pure PowerShell 5.1 + inline C# ROCclr/PAL compute patcher for AMD Adrenalin (25.10.45.xx)
    unlocking live OpenCL 2.1 and AMD HIP 6 GPU compute (gfx1033) on Steam Deck OLED and LCD.
.DESCRIPTION
    Zero external dependencies (no Python, no pip, no third-party DLLs).
    Patches the 3 AMD user-mode compute runtimes inside an amdocl\ sidecar directory:
      - amdocl64.dll    (PE32+ x64 OpenCL 2.1 ICD)
      - amdocl32.dll    (PE32  x86 OpenCL 2.1 ICD)
      - amdhip64_6.dll  (PE32+ x64 AMD HIP 6 runtime)

    Why this works:
      PAL inside all three DLLs already classifies Steam Deck OLED (DEV_1435) and LCD (DEV_163F)
      as Pal::AsicRevision::VanGogh (#41 / 0x29), and amd_comgr_2.dll (v2.9) already compiles
      amdgcn-amd-amdhsa--gfx1033 kernels. ROCclr only rejects #41 at 3 data-table entries per DLL:
        1. PalAsicMap[0] (unused GCN3 Carrizo rev 14 -> VanGogh gfx1033 rev 41, ASLR-safe .reloc).
        2. amd::Isa[gfx1033].runtimePalSupported (0x00 -> 0x01; only gfx103x entry set to 0).
        3. pal::Settings::create switch[rev=41] index byte (case 7 fail -> case 5 gfx103x).

    Supports two discovery modes:
      - Recipe  : Fail-closed exact patching against recipes\26.12.1.json (compute section),
                  verifying source SHA256, size, original PE CheckSum, all 8-byte pre/post
                  context guards, and expected unsigned output SHA256 + PE CheckSum.
      - Pattern : Portable 25.10.45.xx pattern discovery locating standalone "gfx1033\0" VA,
                  PalAsicMap Carrizo/BristolRidge pair, Isa[gfx1033] struct, and the 17-byte
                  pal::Settings::create switch table with strict uniqueness guards.
      - Auto    : Uses Recipe mode when -RecipePath is provided and all 3 source SHA256s match;
                  otherwise runs Pattern mode automatically.

    Cleanly strips stale trailing AMD Authenticode certificates (zeroes Security DataDirectory[4]
    and truncates trailing cert bytes), recomputes and cross-checks PE Optional Header CheckSums
    (pure C# + imagehlp.dll!CheckSumMappedFile for both PE32+ and PE32), and writes
    compute-patch-receipt.json.
.EXAMPLE
    .\src\Patch-VanGoghCompute.ps1 -SourceDir .\work\extracted\Packages\Drivers\Display2\WT6A_INF\amdocl `
        -OutputDir .\work\Display\amdocl -RecipePath .\recipes\26.12.1.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SourceDir,

    [Parameter(Mandatory = $true)]
    [string]$OutputDir,

    [string]$ReceiptPath,

    [string]$RecipePath,

    [ValidateSet('Auto', 'Recipe', 'Pattern')]
    [string]$Mode = 'Auto',

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$csharpSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace DeckAmdAdrenalinV2
{
    public sealed class ComputePeSectionInfo
    {
        public string Name;
        public uint VirtualSize;
        public uint VirtualAddress;
        public uint SizeOfRawData;
        public uint PointerToRawData;
        public uint Characteristics;
    }

    public sealed class ComputePeHeaderInfo
    {
        public bool Is64;
        public int PeOffset;
        public int OptionalHeaderOffset;
        public int ChecksumFieldOffset;
        public int SecurityDirVaOffset;
        public int SecurityDirSizeOffset;
        public ulong ImageBase;
        public uint OriginalChecksum;
        public uint SecurityDirVa;
        public uint SecurityDirSize;
        public int BodyLength;
        public List<ComputePeSectionInfo> Sections = new List<ComputePeSectionInfo>();
    }

    public sealed class ComputePatchEntry
    {
        public int Id;
        public string Name;
        public string Section;
        public int Offset;
        public ulong Va;
        public byte[] Before;
        public byte[] After;
        public int GuardOffset;
        public byte[] GuardBytes;
        public string Purpose;
    }

    public sealed class ComputeFileResult
    {
        public string FileName;
        public string Arch;
        public string ModeUsed;
        public int SourceSize;
        public string SourceSha256;
        public uint SourceChecksum;
        public uint StrippedCertOffset;
        public uint StrippedCertSize;
        public int OutputSize;
        public string OutputSha256;
        public uint OutputChecksum;
        public bool ChecksumValid;
        public bool SecurityDirectoryZeroed;
        public int CodeAndDataBytesChanged;
        public int PeHeaderBytesChanged;
        public int TotalBodyBytesChanged;
        public List<ComputePatchEntry> Patches = new List<ComputePatchEntry>();
        public byte[] OutputBytes;
    }

    public static class ComputePatcher
    {
        [DllImport("imagehlp.dll", SetLastError = true)]
        private static extern IntPtr CheckSumMappedFile(
            IntPtr baseAddress,
            uint fileLength,
            out uint headerSum,
            out uint checkSum);

        public static byte[] ParseHex(string hex)
        {
            if (string.IsNullOrWhiteSpace(hex)) return new byte[0];
            var sb = new StringBuilder(hex.Length);
            for (int i = 0; i < hex.Length; i++)
            {
                char c = hex[i];
                if (!char.IsWhiteSpace(c)) sb.Append(c);
            }
            string clean = sb.ToString();
            if ((clean.Length & 1) != 0)
                throw new ArgumentException("Invalid hex string length: " + hex);
            byte[] res = new byte[clean.Length / 2];
            for (int i = 0; i < res.Length; i++)
                res[i] = Convert.ToByte(clean.Substring(i * 2, 2), 16);
            return res;
        }

        public static string FormatHex(byte[] data)
        {
            if (data == null || data.Length == 0) return string.Empty;
            var sb = new StringBuilder(data.Length * 3 - 1);
            for (int i = 0; i < data.Length; i++)
            {
                if (i > 0) sb.Append(' ');
                sb.Append(data[i].ToString("X2"));
            }
            return sb.ToString();
        }

        public static string ComputeSha256(byte[] data)
        {
            using (var sha = SHA256.Create())
            {
                byte[] hash = sha.ComputeHash(data);
                var sb = new StringBuilder(hash.Length * 2);
                for (int i = 0; i < hash.Length; i++)
                    sb.Append(hash[i].ToString("X2"));
                return sb.ToString();
            }
        }

        public static ushort ReadUInt16(byte[] data, int offset)
        {
            return (ushort)(data[offset] | (data[offset + 1] << 8));
        }

        public static uint ReadUInt32(byte[] data, int offset)
        {
            return (uint)(data[offset]
                | (data[offset + 1] << 8)
                | (data[offset + 2] << 16)
                | (data[offset + 3] << 24));
        }

        public static ulong ReadUInt64(byte[] data, int offset)
        {
            uint lo = ReadUInt32(data, offset);
            uint hi = ReadUInt32(data, offset + 4);
            return ((ulong)hi << 32) | lo;
        }

        public static void WriteUInt32(byte[] data, int offset, uint val)
        {
            data[offset] = (byte)(val & 0xFFu);
            data[offset + 1] = (byte)((val >> 8) & 0xFFu);
            data[offset + 2] = (byte)((val >> 16) & 0xFFu);
            data[offset + 3] = (byte)((val >> 24) & 0xFFu);
        }

        public static void WriteUInt64(byte[] data, int offset, ulong val)
        {
            WriteUInt32(data, offset, (uint)(val & 0xFFFFFFFFUL));
            WriteUInt32(data, offset + 4, (uint)((val >> 32) & 0xFFFFFFFFUL));
        }

        public static ComputePeHeaderInfo ParsePe(byte[] data)
        {
            if (data == null || data.Length < 0x100)
                throw new InvalidDataException("Input is too small to be a valid PE binary.");
            if (data[0] != (byte)'M' || data[1] != (byte)'Z')
                throw new InvalidDataException("Missing MZ header.");

            int peOff = (int)ReadUInt32(data, 0x3C);
            if (peOff < 0 || peOff + 24 > data.Length)
                throw new InvalidDataException("Invalid e_lfanew PE header offset.");
            if (data[peOff] != (byte)'P' || data[peOff + 1] != (byte)'E' || data[peOff + 2] != 0 || data[peOff + 3] != 0)
                throw new InvalidDataException("Missing PE\\0\\0 signature.");

            ushort machine = ReadUInt16(data, peOff + 4);
            ushort numSections = ReadUInt16(data, peOff + 6);
            ushort optSize = ReadUInt16(data, peOff + 20);
            int optOff = peOff + 24;
            if (optOff + optSize > data.Length)
                throw new InvalidDataException("PE optional header extends past EOF.");

            ushort magic = ReadUInt16(data, optOff);
            bool is64;
            ulong imageBase;
            uint numDataDirs;
            int dataDirStart;

            if (machine == 0x8664 && magic == 0x020B)
            {
                is64 = true;
                imageBase = ReadUInt64(data, optOff + 24);
                numDataDirs = ReadUInt32(data, optOff + 108);
                dataDirStart = optOff + 112;
            }
            else if (machine == 0x014C && magic == 0x010B)
            {
                is64 = false;
                imageBase = ReadUInt32(data, optOff + 28);
                numDataDirs = ReadUInt32(data, optOff + 92);
                dataDirStart = optOff + 96;
            }
            else
            {
                throw new InvalidDataException(string.Format(
                    "Unsupported PE machine/magic combination: machine=0x{0:X4}, magic=0x{1:X4}.",
                    machine, magic));
            }

            if (numDataDirs <= 4)
                throw new InvalidDataException("PE optional header does not contain Security DataDirectory[4].");

            var info = new ComputePeHeaderInfo();
            info.Is64 = is64;
            info.PeOffset = peOff;
            info.OptionalHeaderOffset = optOff;
            info.ImageBase = imageBase;
            info.ChecksumFieldOffset = optOff + 64;
            info.OriginalChecksum = ReadUInt32(data, info.ChecksumFieldOffset);
            info.SecurityDirVaOffset = dataDirStart + (4 * 8);
            info.SecurityDirSizeOffset = info.SecurityDirVaOffset + 4;
            info.SecurityDirVa = ReadUInt32(data, info.SecurityDirVaOffset);
            info.SecurityDirSize = ReadUInt32(data, info.SecurityDirSizeOffset);

            if (info.SecurityDirVa == 0u && info.SecurityDirSize == 0u)
            {
                info.BodyLength = data.Length;
            }
            else
            {
                long endCert = (long)info.SecurityDirVa + (long)info.SecurityDirSize;
                if (info.SecurityDirVa == 0u || info.SecurityDirSize == 0u || endCert != data.Length)
                {
                    throw new InvalidDataException(string.Format(
                        "Unexpected PE Security Directory layout: off=0x{0:X}, size=0x{1:X}, fileLen=0x{2:X}.",
                        info.SecurityDirVa, info.SecurityDirSize, data.Length));
                }
                info.BodyLength = (int)info.SecurityDirVa;
            }

            int secTableOff = optOff + optSize;
            if (secTableOff + numSections * 40 > data.Length)
                throw new InvalidDataException("PE section table extends past EOF.");

            for (int i = 0; i < numSections; i++)
            {
                int sOff = secTableOff + i * 40;
                int nameLen = 0;
                while (nameLen < 8 && data[sOff + nameLen] != 0) nameLen++;
                string secName = Encoding.ASCII.GetString(data, sOff, nameLen);
                var sec = new ComputePeSectionInfo();
                sec.Name = secName;
                sec.VirtualSize = ReadUInt32(data, sOff + 8);
                sec.VirtualAddress = ReadUInt32(data, sOff + 12);
                sec.SizeOfRawData = ReadUInt32(data, sOff + 16);
                sec.PointerToRawData = ReadUInt32(data, sOff + 20);
                sec.Characteristics = ReadUInt32(data, sOff + 36);
                info.Sections.Add(sec);
            }

            return info;
        }

        public static ComputePeSectionInfo FindSection(ComputePeHeaderInfo pe, int fileOffset, out ulong va)
        {
            for (int i = 0; i < pe.Sections.Count; i++)
            {
                ComputePeSectionInfo s = pe.Sections[i];
                if (s.SizeOfRawData == 0u) continue;
                uint start = s.PointerToRawData;
                uint end = start + s.SizeOfRawData;
                if (fileOffset >= (int)start && fileOffset < (int)end)
                {
                    va = pe.ImageBase + s.VirtualAddress + (ulong)(fileOffset - (int)start);
                    return s;
                }
            }
            va = 0UL;
            return null;
        }

        public static int VaToFileOffset(ComputePeHeaderInfo pe, ulong va)
        {
            if (va < pe.ImageBase) return -1;
            ulong rva64 = va - pe.ImageBase;
            if (rva64 > 0xFFFFFFFFUL) return -1;
            uint rva = (uint)rva64;
            for (int i = 0; i < pe.Sections.Count; i++)
            {
                ComputePeSectionInfo s = pe.Sections[i];
                if (s.SizeOfRawData == 0u) continue;
                if (rva >= s.VirtualAddress && rva < s.VirtualAddress + s.SizeOfRawData)
                {
                    return (int)(s.PointerToRawData + (rva - s.VirtualAddress));
                }
            }
            return -1;
        }

        public static uint ComputePeChecksumPure(byte[] data, int checksumFieldOffset)
        {
            ulong sum = 0UL;
            int len = data.Length;
            int i = 0;
            while (i + 1 < len)
            {
                if (i == checksumFieldOffset || i == checksumFieldOffset + 2)
                {
                    i += 2;
                    continue;
                }
                ushort word = (ushort)(data[i] | (data[i + 1] << 8));
                sum += word;
                if (sum > 0xFFFFFFFFUL)
                {
                    sum = (sum & 0xFFFFFFFFUL) + (sum >> 32);
                }
                i += 2;
            }
            if (i < len)
            {
                sum += data[i];
            }
            sum = (sum & 0xFFFFUL) + (sum >> 16);
            sum = (sum & 0xFFFFUL) + (sum >> 16);
            return (uint)((sum + (ulong)len) & 0xFFFFFFFFUL);
        }

        public static uint ComputePeChecksumWithCrossCheck(byte[] data, int checksumFieldOffset)
        {
            uint pureSum = ComputePeChecksumPure(data, checksumFieldOffset);
            GCHandle handle = GCHandle.Alloc(data, GCHandleType.Pinned);
            try
            {
                uint hdrSum;
                uint apiSum;
                IntPtr ptr = CheckSumMappedFile(handle.AddrOfPinnedObject(), (uint)data.Length, out hdrSum, out apiSum);
                if (ptr != IntPtr.Zero && apiSum != pureSum)
                {
                    throw new InvalidOperationException(string.Format(
                        "PE CheckSum mismatch between pure implementation (0x{0:X8}) and imagehlp!CheckSumMappedFile (0x{1:X8}).",
                        pureSum, apiSum));
                }
            }
            finally
            {
                handle.Free();
            }
            return pureSum;
        }

        private static bool BytesEqualAt(byte[] buf, int offset, byte[] expected)
        {
            if (offset < 0 || offset + expected.Length > buf.Length) return false;
            for (int i = 0; i < expected.Length; i++)
            {
                if (buf[offset + i] != expected[i]) return false;
            }
            return true;
        }

        public static int CountPattern(byte[] haystack, int limit, byte[] needle)
        {
            int count = 0;
            int maxStart = limit - needle.Length;
            if (maxStart < 0 || needle.Length == 0) return 0;
            byte first = needle[0];
            for (int i = 0; i <= maxStart; i++)
            {
                if (haystack[i] != first) continue;
                bool ok = true;
                for (int j = 1; j < needle.Length; j++)
                {
                    if (haystack[i + j] != needle[j]) { ok = false; break; }
                }
                if (ok) count++;
            }
            return count;
        }

        private static List<int> FindAllInRange(byte[] buf, int start, int end, byte[] needle)
        {
            var hits = new List<int>();
            int maxStart = end - needle.Length;
            if (maxStart < start || needle.Length == 0) return hits;
            byte first = needle[0];
            for (int i = start; i <= maxStart; i++)
            {
                if (buf[i] != first) continue;
                bool ok = true;
                for (int j = 1; j < needle.Length; j++)
                {
                    if (buf[i + j] != needle[j]) { ok = false; break; }
                }
                if (ok) hits.Add(i);
            }
            return hits;
        }

        private static ComputePeSectionInfo GetSectionByName(ComputePeHeaderInfo pe, string name)
        {
            for (int i = 0; i < pe.Sections.Count; i++)
            {
                if (string.Equals(pe.Sections[i].Name, name, StringComparison.Ordinal))
                    return pe.Sections[i];
            }
            return null;
        }

        public static ComputeFileResult ApplyRecipe(
            string fileName,
            byte[] source,
            string expectedSourceSha256,
            int expectedSourceSize,
            uint expectedSourceChecksum,
            ComputePatchEntry[] recipePatches)
        {
            string srcSha = ComputeSha256(source);
            if (expectedSourceSize > 0 && source.Length != expectedSourceSize)
                throw new InvalidDataException(string.Format("{0}: source size mismatch (expected {1}, got {2}).", fileName, expectedSourceSize, source.Length));
            if (!string.IsNullOrEmpty(expectedSourceSha256) && !string.Equals(srcSha, expectedSourceSha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException(string.Format("{0}: source SHA256 mismatch (expected {1}, got {2}).", fileName, expectedSourceSha256, srcSha));

            ComputePeHeaderInfo pe = ParsePe(source);
            if (expectedSourceChecksum != 0u && pe.OriginalChecksum != expectedSourceChecksum)
                throw new InvalidDataException(string.Format("{0}: source PE CheckSum mismatch (expected 0x{1:X8}, got 0x{2:X8}).", fileName, expectedSourceChecksum, pe.OriginalChecksum));

            var occupied = new List<int[]>();
            var validated = new List<ComputePatchEntry>();
            for (int i = 0; i < recipePatches.Length; i++)
            {
                ComputePatchEntry p = recipePatches[i];
                if (p.Before.Length != p.After.Length)
                    throw new InvalidDataException(fileName + ": patch #" + p.Id + " changes byte length.");
                ulong va;
                ComputePeSectionInfo sec = FindSection(pe, p.Offset, out va);
                if (sec == null || !string.Equals(sec.Name, p.Section, StringComparison.Ordinal))
                    throw new InvalidDataException(string.Format("{0}: patch #{1} section mismatch at 0x{2:X8} (expected {3}, got {4}).",
                        fileName, p.Id, p.Offset, p.Section, sec == null ? "<none>" : sec.Name));
                if (!BytesEqualAt(source, p.Offset, p.Before))
                    throw new InvalidDataException(string.Format("{0}: patch #{1} ({2}) pre-condition byte mismatch at 0x{3:X8}.",
                        fileName, p.Id, p.Name, p.Offset));
                if (p.GuardBytes != null && p.GuardBytes.Length > 0)
                {
                    if (!BytesEqualAt(source, p.GuardOffset, p.GuardBytes))
                        throw new InvalidDataException(string.Format("{0}: patch #{1} ({2}) context guard mismatch at 0x{3:X8}.",
                            fileName, p.Id, p.Name, p.GuardOffset));
                    int rel = p.Offset - p.GuardOffset;
                    if (rel < 0 || rel + p.Before.Length > p.GuardBytes.Length)
                        throw new InvalidDataException(fileName + ": patch #" + p.Id + " context guard does not enclose patch offset.");
                    if (CountPattern(source, pe.BodyLength, p.GuardBytes) != 1)
                        throw new InvalidDataException(fileName + ": patch #" + p.Id + " context guard is not unique in PE body.");
                }
                int end = p.Offset + p.Before.Length;
                for (int o = 0; o < occupied.Count; o++)
                {
                    if (p.Offset < occupied[o][1] && occupied[o][0] < end)
                        throw new InvalidDataException(fileName + ": patch #" + p.Id + " overlaps another patch.");
                }
                occupied.Add(new int[] { p.Offset, end });
                p.Va = va;
                validated.Add(p);
            }

            return FinalizePatchedBinary(fileName, source, srcSha, pe, "Recipe", validated);
        }

        public static ComputeFileResult ApplyPattern(string fileName, byte[] source)
        {
            string srcSha = ComputeSha256(source);
            ComputePeHeaderInfo pe = ParsePe(source);

            ComputePeSectionInfo textSec = GetSectionByName(pe, ".text");
            ComputePeSectionInfo rdataSec = GetSectionByName(pe, ".rdata");
            if (textSec == null || rdataSec == null)
                throw new InvalidDataException(fileName + ": missing required .text or .rdata section.");

            int textStart = (int)textSec.PointerToRawData;
            int textEnd = Math.Min(pe.BodyLength, textStart + (int)textSec.SizeOfRawData);
            int rdataStart = (int)rdataSec.PointerToRawData;
            int rdataEnd = Math.Min(pe.BodyLength, rdataStart + (int)rdataSec.SizeOfRawData);

            // 1. Locate standalone "gfx1033\0" string in .rdata (preceded by NUL so "VANGOGH:gfx1033\0" is excluded)
            byte[] gfx1033Nul = new byte[] { (byte)'g', (byte)'f', (byte)'x', (byte)'1', (byte)'0', (byte)'3', (byte)'3', 0x00 };
            List<int> strHits = FindAllInRange(source, rdataStart, rdataEnd, gfx1033Nul);
            var exactStrHits = new List<int>();
            for (int i = 0; i < strHits.Count; i++)
            {
                int off = strHits[i];
                if (off == rdataStart || source[off - 1] == 0x00)
                {
                    exactStrHits.Add(off);
                }
            }
            if (exactStrHits.Count != 1)
            {
                throw new InvalidOperationException(string.Format(
                    "{0}: UNSUPPORTED COMPUTE BINARY: expected exactly 1 standalone 'gfx1033' string in .rdata, found {1}.",
                    fileName, exactStrHits.Count));
            }
            int gfx1033Off = exactStrHits[0];
            ulong gfx1033Va = pe.ImageBase + rdataSec.VirtualAddress + (ulong)(gfx1033Off - rdataStart);

            var patches = new List<ComputePatchEntry>();

            // 2. Locate PalAsicMap[0] (Carrizo gfx(8,0,1) gfxIp=3 palRev=14 followed immediately by Bristol Ridge palRev=15)
            byte[] carrizoPrefix = ParseHex("08 00 00 00 00 00 00 00 01 00 00 00 03 00 00 00");
            byte[] carrizoName = Encoding.ASCII.GetBytes("Carrizo\0");
            int mapStride = pe.Is64 ? 0x20 : 0x18;
            int revFieldOff = pe.Is64 ? 0x18 : 0x14;
            List<int> mapCandidates = FindAllInRange(source, rdataStart, rdataEnd - (mapStride * 2), carrizoPrefix);
            var mapMatches = new List<int>();
            for (int i = 0; i < mapCandidates.Count; i++)
            {
                int off = mapCandidates[i];
                ulong nameVa = pe.Is64 ? ReadUInt64(source, off + 0x10) : ReadUInt32(source, off + 0x10);
                uint rev0 = ReadUInt32(source, off + revFieldOff);
                if (rev0 != 14u) continue;
                int nameOff = VaToFileOffset(pe, nameVa);
                if (nameOff < 0 || !BytesEqualAt(source, nameOff, carrizoName)) continue;
                // Verify entry [1] (Bristol Ridge: gfx(8,0,1), gfxIp=3, palRev=15) follows immediately
                if (!BytesEqualAt(source, off + mapStride, carrizoPrefix)) continue;
                uint rev1 = ReadUInt32(source, off + mapStride + revFieldOff);
                if (rev1 != 15u) continue;
                mapMatches.Add(off);
            }
            if (mapMatches.Count != 1)
            {
                throw new InvalidOperationException(string.Format(
                    "{0}: UNSUPPORTED COMPUTE BINARY: expected exactly 1 PalAsicMap Carrizo/BristolRidge pair in .rdata, found {1}.",
                    fileName, mapMatches.Count));
            }
            int mapOff = mapMatches[0];
            // Fail-safe: confirm palRev 41 (0x29) is not already present in the next 36 entries
            for (int idx = 0; idx < 36; idx++)
            {
                int eOff = mapOff + (idx * mapStride);
                if (eOff + mapStride > rdataEnd) break;
                if (ReadUInt32(source, eOff + revFieldOff) == 41u)
                {
                    throw new InvalidOperationException(fileName + ": PalAsicMap already contains palRev 41 (VanGogh).");
                }
            }
            byte[] mapBefore = new byte[mapStride];
            Array.Copy(source, mapOff, mapBefore, 0, mapStride);
            byte[] mapAfter = new byte[mapStride];
            WriteUInt32(mapAfter, 0x00, 10u);
            WriteUInt32(mapAfter, 0x04, 3u);
            WriteUInt32(mapAfter, 0x08, 3u);
            WriteUInt32(mapAfter, 0x0C, 9u);
            if (pe.Is64)
            {
                WriteUInt64(mapAfter, 0x10, gfx1033Va);
                WriteUInt32(mapAfter, 0x18, 41u);
                WriteUInt32(mapAfter, 0x1C, 0u);
            }
            else
            {
                WriteUInt32(mapAfter, 0x10, (uint)gfx1033Va);
                WriteUInt32(mapAfter, 0x14, 41u);
            }
            ulong mapVa;
            FindSection(pe, mapOff, out mapVa);
            patches.Add(new ComputePatchEntry
            {
                Id = 1,
                Name = "PalAsicMap[0] VanGogh gfx1033 (palRev=41)",
                Section = ".rdata",
                Offset = mapOff,
                Va = mapVa,
                Before = mapBefore,
                After = mapAfter,
                Purpose = "Repurpose unused GCN3 Carrizo slot in PalAsicMap to map Pal::AsicRevision::VanGogh (#41 / 0x29) to gfx1033."
            });

            // 3. Locate amd::Isa[gfx1033] struct in .rdata and flip runtimePalSupported (0x00 -> 0x01)
            byte[] isaSig = new byte[pe.Is64 ? 32 : 24];
            if (pe.Is64)
            {
                WriteUInt64(isaSig, 0, gfx1033Va);
                WriteUInt64(isaSig, 8, gfx1033Va);
                isaSig[16] = 1; isaSig[17] = 0; isaSig[18] = 0; isaSig[19] = 0;
                WriteUInt32(isaSig, 20, 10u);
                WriteUInt32(isaSig, 24, 3u);
                WriteUInt32(isaSig, 28, 3u);
            }
            else
            {
                WriteUInt32(isaSig, 0, (uint)gfx1033Va);
                WriteUInt32(isaSig, 4, (uint)gfx1033Va);
                isaSig[8] = 1; isaSig[9] = 0; isaSig[10] = 0; isaSig[11] = 0;
                WriteUInt32(isaSig, 12, 10u);
                WriteUInt32(isaSig, 16, 3u);
                WriteUInt32(isaSig, 20, 3u);
            }
            List<int> isaHits = FindAllInRange(source, rdataStart, rdataEnd, isaSig);
            if (isaHits.Count != 1)
            {
                throw new InvalidOperationException(string.Format(
                    "{0}: UNSUPPORTED COMPUTE BINARY: expected exactly 1 amd::Isa[gfx1033] entry with runtimePalSupported=0, found {1}.",
                    fileName, isaHits.Count));
            }
            int isaFlagOff = isaHits[0] + (pe.Is64 ? 0x11 : 0x09);
            ulong isaFlagVa;
            FindSection(pe, isaFlagOff, out isaFlagVa);
            patches.Add(new ComputePatchEntry
            {
                Id = 2,
                Name = "Isa[gfx1033].runtimePalSupported",
                Section = ".rdata",
                Offset = isaFlagOff,
                Va = isaFlagVa,
                Before = new byte[] { 0x00 },
                After = new byte[] { 0x01 },
                Purpose = "Enable runtimePalSupported flag on the existing gfx1033 amd::Isa entry (only gfx103x entry set to 0)."
            });

            // 4. Locate pal::Settings::create switch index table in .text centered on slot 0x23 (rev=41)
            byte[] switchSig = ParseHex("04 07 04 05 05 05 05 07 07 07 07 06 06 06 05 07 07");
            List<int> swHits = FindAllInRange(source, textStart, textEnd, switchSig);
            if (swHits.Count != 1)
            {
                throw new InvalidOperationException(string.Format(
                    "{0}: UNSUPPORTED COMPUTE BINARY: expected exactly 1 pal::Settings::create switch index signature in .text, found {1}.",
                    fileName, swHits.Count));
            }
            int swSlotOff = swHits[0] + 8;
            ulong swSlotVa;
            FindSection(pe, swSlotOff, out swSlotVa);
            patches.Add(new ComputePatchEntry
            {
                Id = 3,
                Name = "pal::Settings::create switch[rev=41]",
                Section = ".text",
                Offset = swSlotOff,
                Va = swSlotVa,
                Before = new byte[] { 0x07 },
                After = new byte[] { 0x05 },
                Purpose = "Route Pal::AsicRevision::VanGogh (#41, slot 0x23) to the gfx103x case (5) instead of default failure (7)."
            });

            return FinalizePatchedBinary(fileName, source, srcSha, pe, "Pattern", patches);
        }

        private static ComputeFileResult FinalizePatchedBinary(
            string fileName,
            byte[] source,
            string srcSha,
            ComputePeHeaderInfo pe,
            string modeUsed,
            List<ComputePatchEntry> patches)
        {
            byte[] output = new byte[pe.BodyLength];
            Array.Copy(source, 0, output, 0, pe.BodyLength);

            int codeAndDataChanged = 0;
            for (int i = 0; i < patches.Count; i++)
            {
                ComputePatchEntry p = patches[i];
                for (int b = 0; b < p.After.Length; b++)
                {
                    if (output[p.Offset + b] != p.After[b]) codeAndDataChanged++;
                    output[p.Offset + b] = p.After[b];
                }
            }

            // Strip stale Authenticode Security DataDirectory[4]
            WriteUInt32(output, pe.SecurityDirVaOffset, 0u);
            WriteUInt32(output, pe.SecurityDirSizeOffset, 0u);

            // Recompute & verify PE CheckSum
            uint newChecksum = ComputePeChecksumWithCrossCheck(output, pe.ChecksumFieldOffset);
            WriteUInt32(output, pe.ChecksumFieldOffset, newChecksum);
            uint verifiedChecksum = ComputePeChecksumWithCrossCheck(output, pe.ChecksumFieldOffset);
            bool checksumValid = (verifiedChecksum == newChecksum);
            if (!checksumValid)
                throw new InvalidOperationException(fileName + ": PE CheckSum post-write verification failed.");

            int totalBodyChanged = 0;
            for (int i = 0; i < pe.BodyLength; i++)
            {
                if (source[i] != output[i]) totalBodyChanged++;
            }

            var res = new ComputeFileResult();
            res.FileName = fileName;
            res.Arch = pe.Is64 ? "x64" : "x86";
            res.ModeUsed = modeUsed;
            res.SourceSize = source.Length;
            res.SourceSha256 = srcSha;
            res.SourceChecksum = pe.OriginalChecksum;
            res.StrippedCertOffset = pe.SecurityDirVa;
            res.StrippedCertSize = pe.SecurityDirSize;
            res.OutputSize = output.Length;
            res.OutputSha256 = ComputeSha256(output);
            res.OutputChecksum = newChecksum;
            res.ChecksumValid = checksumValid;
            res.SecurityDirectoryZeroed = (ReadUInt32(output, pe.SecurityDirVaOffset) == 0u && ReadUInt32(output, pe.SecurityDirSizeOffset) == 0u);
            res.CodeAndDataBytesChanged = codeAndDataChanged;
            res.PeHeaderBytesChanged = totalBodyChanged - codeAndDataChanged;
            res.TotalBodyBytesChanged = totalBodyChanged;
            res.Patches = patches;
            res.OutputBytes = output;
            return res;
        }
    }
}
'@

if (-not ('DeckAmdAdrenalinV2.ComputePatcher' -as [type])) {
    Add-Type -TypeDefinition $csharpSource -Language CSharp
}

function ConvertFrom-HexOffset([string]$Hex) {
    $clean = $Hex.Trim()
    if ($clean.StartsWith('0x', [StringComparison]::OrdinalIgnoreCase)) {
        $clean = $clean.Substring(2)
    }
    return [Convert]::ToInt32($clean, 16)
}

function ConvertFrom-HexUInt32([string]$Hex) {
    $clean = $Hex.Trim()
    if ($clean.StartsWith('0x', [StringComparison]::OrdinalIgnoreCase)) {
        $clean = $clean.Substring(2)
    }
    return [Convert]::ToUInt32($clean, 16)
}

function Write-AtomicFile([string]$Path, [byte[]]$Bytes) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        $null = New-Item -ItemType Directory -Path $dir -Force
    }
    $tmp = "$Path.tmp.$([Guid]::NewGuid().ToString('N'))"
    try {
        [IO.File]::WriteAllBytes($tmp, $Bytes)
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Force
        }
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

$resolvedSourceDir = [IO.Path]::GetFullPath($SourceDir)
$resolvedOutputDir = [IO.Path]::GetFullPath($OutputDir)
if (-not (Test-Path -LiteralPath $resolvedSourceDir -PathType Container)) {
    throw "Source amdocl directory not found: $resolvedSourceDir"
}
if (-not $ReceiptPath) {
    $ReceiptPath = Join-Path $resolvedOutputDir 'compute-patch-receipt.json'
}
$resolvedReceipt = [IO.Path]::GetFullPath($ReceiptPath)

$targetFiles = @('amdocl64.dll', 'amdocl32.dll', 'amdhip64_6.dll')
$sourceBytesMap = @{}
$sourceShaMap = @{}
foreach ($fn in $targetFiles) {
    $p = Join-Path $resolvedSourceDir $fn
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
        throw "Required AMD compute DLL not found: $p"
    }
    $bytes = [IO.File]::ReadAllBytes($p)
    $sourceBytesMap[$fn] = $bytes
    $sourceShaMap[$fn] = [DeckAmdAdrenalinV2.ComputePatcher]::ComputeSha256($bytes)
}

$recipe = $null
$useRecipe = $false
if ($Mode -eq 'Recipe') {
    if (-not $RecipePath) {
        throw 'Recipe mode requires -RecipePath.'
    }
    if (-not (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
        throw "Recipe file not found: $RecipePath"
    }
    $recipe = [IO.File]::ReadAllText($RecipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if (-not ($recipe.PSObject.Properties.Name -contains 'compute') -or $null -eq $recipe.compute -or $null -eq $recipe.compute.files) {
        throw "Recipe '$RecipePath' does not contain a 'compute.files' section."
    }
    $useRecipe = $true
} elseif ($Mode -eq 'Auto' -and $RecipePath) {
    if (-not (Test-Path -LiteralPath $RecipePath -PathType Leaf)) {
        throw "Recipe file not found: $RecipePath"
    }
    $candidate = [IO.File]::ReadAllText($RecipePath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if (($candidate.PSObject.Properties.Name -contains 'compute') -and $null -ne $candidate.compute -and $null -ne $candidate.compute.files) {
        $allMatch = $true
        foreach ($fn in $targetFiles) {
            $recFile = @($candidate.compute.files | Where-Object { $_.file_name -ieq $fn }) | Select-Object -First 1
            if (-not $recFile -or -not [string]::Equals([string]$recFile.source_sha256, $sourceShaMap[$fn], [StringComparison]::OrdinalIgnoreCase)) {
                $allMatch = $false
                break
            }
        }
        if ($allMatch) {
            $recipe = $candidate
            $useRecipe = $true
        }
    }
}

$fileReceipts = @()
$results = @()
$totalPatchSites = 0

foreach ($fn in $targetFiles) {
    $srcBytes = $sourceBytesMap[$fn]
    $res = $null
    if ($useRecipe) {
        $recFile = @($recipe.compute.files | Where-Object { $_.file_name -ieq $fn }) | Select-Object -First 1
        if (-not $recFile) {
            throw "Recipe compute.files is missing entry for '$fn'."
        }
        $plist = [Collections.Generic.List[DeckAmdAdrenalinV2.ComputePatchEntry]]::new()
        foreach ($p in $recFile.patches) {
            $e = New-Object DeckAmdAdrenalinV2.ComputePatchEntry
            $e.Id = [int]$p.id
            $e.Name = [string]$p.name
            $e.Section = [string]$p.section
            $e.Offset = ConvertFrom-HexOffset ([string]$p.offset)
            $e.Before = [DeckAmdAdrenalinV2.ComputePatcher]::ParseHex([string]$p.before)
            $e.After = [DeckAmdAdrenalinV2.ComputePatcher]::ParseHex([string]$p.after)
            if ($p.guard_offset -and $p.guard_bytes) {
                $e.GuardOffset = ConvertFrom-HexOffset ([string]$p.guard_offset)
                $e.GuardBytes = [DeckAmdAdrenalinV2.ComputePatcher]::ParseHex([string]$p.guard_bytes)
            }
            $e.Purpose = [string]$p.purpose
            $plist.Add($e)
        }
        $res = [DeckAmdAdrenalinV2.ComputePatcher]::ApplyRecipe(
            $fn,
            $srcBytes,
            [string]$recFile.source_sha256,
            [int]$recFile.source_size,
            (ConvertFrom-HexUInt32 ([string]$recFile.source_pe_checksum)),
            $plist.ToArray()
        )
        if ($recFile.expected_unsigned_sha256 -and -not [string]::Equals($res.OutputSha256, [string]$recFile.expected_unsigned_sha256, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Recipe output SHA256 mismatch for ${fn}: expected $($recFile.expected_unsigned_sha256), got $($res.OutputSha256)."
        }
        if ($recFile.expected_unsigned_pe_checksum) {
            $expCsum = ConvertFrom-HexUInt32 ([string]$recFile.expected_unsigned_pe_checksum)
            if ($res.OutputChecksum -ne $expCsum) {
                throw ("Recipe output PE CheckSum mismatch for {0}: expected 0x{1:X8}, got 0x{2:X8}." -f $fn, $expCsum, $res.OutputChecksum)
            }
        }
    } else {
        $res = [DeckAmdAdrenalinV2.ComputePatcher]::ApplyPattern($fn, $srcBytes)
    }

    $results += $res
    $totalPatchSites += $res.Patches.Count

    $patchRecords = @()
    foreach ($p in $res.Patches) {
        $patchRecords += [ordered]@{
            id      = $p.Id
            name    = $p.Name
            section = $p.Section
            offset  = ('0x{0:X8}' -f $p.Offset)
            va      = ('0x{0:X}' -f $p.Va)
            length  = $p.Before.Length
            before  = [DeckAmdAdrenalinV2.ComputePatcher]::FormatHex($p.Before)
            after   = [DeckAmdAdrenalinV2.ComputePatcher]::FormatHex($p.After)
            purpose = $p.Purpose
        }
    }

    $fileReceipts += [ordered]@{
        file_name = $res.FileName
        arch      = $res.Arch
        mode_used = $res.ModeUsed
        source    = [ordered]@{
            size                         = $res.SourceSize
            sha256                       = $res.SourceSha256
            pe_checksum                  = ('0x{0:X8}' -f $res.SourceChecksum)
            stripped_authenticode_offset = ('0x{0:X8}' -f $res.StrippedCertOffset)
            stripped_authenticode_size   = [int]$res.StrippedCertSize
        }
        output    = [ordered]@{
            size                      = $res.OutputSize
            sha256                    = $res.OutputSha256
            pe_checksum               = ('0x{0:X8}' -f $res.OutputChecksum)
            pe_checksum_valid         = [bool]$res.ChecksumValid
            security_directory_zeroed = [bool]$res.SecurityDirectoryZeroed
            state                     = 'unsigned-clean-pe-ready-for-testsig'
        }
        diff_summary = [ordered]@{
            patch_site_count             = $res.Patches.Count
            code_and_data_bytes_changed  = $res.CodeAndDataBytesChanged
            pe_header_bytes_changed      = $res.PeHeaderBytesChanged
            total_body_bytes_changed     = $res.TotalBodyBytesChanged
            trailing_cert_bytes_stripped = [int]$res.StrippedCertSize
        }
        patches   = $patchRecords
    }
}

$receipt = [ordered]@{
    schema            = 'deck-amd-adrenalin-compute-patch-receipt/v1'
    mode_used         = if ($useRecipe) { 'Recipe' } else { 'Pattern' }
    target_asic       = 'Pal::AsicRevision::VanGogh (#41 / 0x29 / gfx1033)'
    file_count        = $results.Count
    total_patch_sites = $totalPatchSites
    files             = $fileReceipts
    written           = (-not $DryRun.IsPresent)
}

if (-not $DryRun) {
    if (-not (Test-Path -LiteralPath $resolvedOutputDir)) {
        $null = New-Item -ItemType Directory -Path $resolvedOutputDir -Force
    }
    foreach ($res in $results) {
        $dstPath = Join-Path $resolvedOutputDir $res.FileName
        Write-AtomicFile -Path $dstPath -Bytes $res.OutputBytes
        $writtenSha = (Get-FileHash -LiteralPath $dstPath -Algorithm SHA256).Hash.ToUpperInvariant()
        if ($writtenSha -ne $res.OutputSha256) {
            throw "Post-write SHA256 verification failed on $dstPath."
        }
    }
    $receiptJson = ($receipt | ConvertTo-Json -Depth 8) + "`n"
    Write-AtomicFile -Path $resolvedReceipt -Bytes ([Text.UTF8Encoding]::new($false).GetBytes($receiptJson))
}

$global:LASTEXITCODE = 0
[PSCustomObject]$receipt
