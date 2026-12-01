using System;
using System.Globalization;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using UnityEngine;

namespace MU3.Mod.LowLatency;

[MonoModIfFlag(nameof(PatchConfig.LowLatency))]
internal static class AudioPeriod
{
    private enum AudioPeriodStatus
    {
        Success = 0,
        Unsupported = 0x00070001,
        AlreadyAttempted = 0x00070002,
        ComUnavailable = 0x00070003,
        NoOutputDevice = 0x00070004,
        NeedsWindows10 = 0x00070005,
        ActivationFailed = 0x00070006,
        FormatUnavailable = 0x00070007,
        PeriodQueryFailed = 0x00070008,
        AlreadyMinimum = 0x00070009,
        NoShorterPeriod = 0x0007000A,
        StreamFailed = 0x0007000B,
        StartFailed = 0x0007000C,
        ThreadFailed = 0x0007000D
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Periods
    {
        public uint Minimum;
        public uint Default;
        public uint Current;
        public uint Rate;
    }

    private const string LogPrefix = "[Steroid][LowLatency] ";
    private const string Name = nameof(MonoMod.LowLatencyConfig.MinimumAudioPeriod);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate AudioPeriodStatus StartDelegate(out Periods periods);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ReleaseDelegate();

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int DetailDelegate();

    private static ReleaseDelegate _release;

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatency))]
    internal static void Start(ApplicationMU3 application)
    {
        if (!MonoMod.LowLatencyConfig.MinimumAudioPeriod)
            return;
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3latency.dll");
            var status = module.GetFunction<StartDelegate>("mu3_audio_period_start")(out var periods);
            switch (status)
            {
                case AudioPeriodStatus.Success:
                    _release = module.GetFunction<ReleaseDelegate>("mu3_audio_period_release");
                    application.gameObject.AddComponent<Releaser>();
                    if (periods.Current == periods.Minimum)
                        Debug.Log(LogPrefix + Name + ": audio engine period " + Frames(periods.Minimum, periods.Rate)
                                  + ", default " + Frames(periods.Default, periods.Rate) + ".");
                    else
                        Debug.LogWarning(LogPrefix + Name + ": asked for " + Frames(periods.Minimum, periods.Rate)
                                         + ", default " + Frames(periods.Default, periods.Rate)
                                         + ", but the audio engine runs at " + Frames(periods.Current, periods.Rate) + ".");
                    break;
                case AudioPeriodStatus.AlreadyMinimum:
                    Debug.Log(LogPrefix + Name + " not needed: the audio engine period is already at its minimum, "
                              + Frames(periods.Current, periods.Rate) + ".");
                    break;
                case AudioPeriodStatus.NoShorterPeriod:
                    Debug.Log(LogPrefix + Name + " not active: the output device offers no period shorter than its default, "
                              + Frames(periods.Default, periods.Rate) + ".");
                    break;
                case AudioPeriodStatus.NeedsWindows10:
                    Debug.Log(LogPrefix + Name + " not active: it needs Windows 10 or later.");
                    break;
                default:
                    var detail = module.GetFunction<DetailDelegate>("mu3_audio_period_detail")();
                    Debug.LogWarning(LogPrefix + Name + " not active: " + status + " (0x" + ((int)status).ToString("X8")
                                     + ", HRESULT 0x" + detail.ToString("X8") + ").");
                    break;
            }
        }
        catch (Exception exception)
        {
            Debug.LogError(LogPrefix + Name + " activation failed: " + exception);
        }
    }

    private static string Frames(uint frames, uint rate)
    {
        return frames + " frames (" + (frames * 1000.0 / rate).ToString("0.00", CultureInfo.InvariantCulture) + " ms)";
    }

    private sealed class Releaser : MonoBehaviour
    {
        private void OnApplicationQuit()
        {
            _release();
        }
    }
}
