using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace MU3.Mod.UnityPlayerHooks;

internal static class CpuLayout
{
    private const int MaximumCores = 8;
    private const int MinimumLogical = 4;
    private const int EntryHeaderSize = 8;
    private const int CpuSetEntrySize = 20;
    private const uint CpuSetInformationType = 0;
    private const string Untested = ", a layout it has not been tested on";

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessAffinityMask(IntPtr process, out UIntPtr processMask, out UIntPtr systemMask);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemCpuSetInformation(byte[] information, uint length, out uint returned, IntPtr process, uint flags);

    public static string Unsupported()
    {
        var process = GetCurrentProcess();
        if (!GetProcessAffinityMask(process, out var processMask, out _))
            throw new InvalidOperationException("GetProcessAffinityMask failed (" + Marshal.GetLastWin32Error() + ").");
        byte[] buffer;
        uint length;
        try
        {
            GetSystemCpuSetInformation(null, 0, out length, process, 0);
            buffer = new byte[length];
            if (length == 0 || !GetSystemCpuSetInformation(buffer, length, out length, process, 0))
                throw new InvalidOperationException("GetSystemCpuSetInformation failed (" + Marshal.GetLastWin32Error() + ").");
        }
        catch (EntryPointNotFoundException)
        {
            return "Windows reports the processor layout only from Windows 10 on";
        }

        var allowed = processMask.ToUInt64();
        var logical = 0;
        var severalGroups = false;
        var cores = new HashSet<byte>();
        var coreTypes = new HashSet<byte>();
        var cacheGroups = new HashSet<byte>();
        for (var offset = 0; offset + EntryHeaderSize <= length;)
        {
            var size = (int)BitConverter.ToUInt32(buffer, offset);
            if (size < EntryHeaderSize || offset + size > length)
                throw new InvalidOperationException("GetSystemCpuSetInformation returned an entry of " + size + " bytes at offset " + offset + ".");
            if (BitConverter.ToUInt32(buffer, offset + 4) == CpuSetInformationType)
            {
                if (size < CpuSetEntrySize)
                    throw new InvalidOperationException("GetSystemCpuSetInformation returned a CPU set entry of " + size + " bytes.");
                var index = buffer[offset + 14];
                if (BitConverter.ToUInt16(buffer, offset + 12) != 0)
                    severalGroups = true;
                else if (index < 64 && ((allowed >> index) & 1UL) != 0)
                {
                    logical++;
                    cores.Add(buffer[offset + 15]);
                    cacheGroups.Add(buffer[offset + 16]);
                    coreTypes.Add(buffer[offset + 18]);
                }
            }

            offset += size;
        }

        if (severalGroups)
            return "this PC has more than 64 logical processors" + Untested;
        if (coreTypes.Count > 1)
            return "its cores are of different types" + Untested;
        if (cacheGroups.Count > 1)
            return "its cores are split into more than one cache group" + Untested;
        if (cores.Count > MaximumCores)
            return "it has more than " + MaximumCores + " cores" + Untested;
        if (logical < MinimumLogical)
            return "the game can use fewer than " + MinimumLogical + " logical processors";
        return null;
    }
}
