using System;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using UnityEngine;
using static MU3.Mod.LowLatencyAudio.ShortQueue;

namespace MU3.Mod.LowLatencyAudio;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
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

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate AudioPeriodStatus StartDelegate(out Periods periods);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ReleaseDelegate();

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int DetailDelegate();

    private const string NotShortened = ": Windows did not shorten the audio step, so sound comes out a few milliseconds later than it could";

    private static ReleaseDelegate _release;

    internal static void Start(ApplicationMU3 application)
    {
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3audio.dll");
            var status = module.GetFunction<StartDelegate>("mu3_audio_period_start")(out var periods);
            switch (status)
            {
                case AudioPeriodStatus.Success:
                    _release = module.GetFunction<ReleaseDelegate>("mu3_audio_period_release");
                    application.gameObject.AddComponent<Releaser>();
                    if (periods.Current != periods.Minimum)
                        Debug.LogWarning(LogPrefix + Name + NotShortened + ".");
                    break;
                case AudioPeriodStatus.AlreadyMinimum:
                    break;
                case AudioPeriodStatus.NoShorterPeriod:
                    Debug.Log(LogPrefix + Name + ": your output device has no shorter audio step, so sound comes out a few milliseconds later than it could.");
                    break;
                case AudioPeriodStatus.NeedsWindows10:
                    Debug.Log(LogPrefix + Name + ": sound comes out a few milliseconds later than it could; the shortest delay needs Windows 10 or later.");
                    break;
                default:
                    var detail = module.GetFunction<DetailDelegate>("mu3_audio_period_detail")();
                    Debug.LogWarning(LogPrefix + Name + NotShortened + " (0x" + (detail != 0 ? detail : (int)status).ToString("X8") + ").");
                    break;
            }
        }
        catch (Exception exception)
        {
            Debug.LogWarning(LogPrefix + Name + NotShortened + " (" + exception.Message + ").");
        }
    }

    private sealed class Releaser : MonoBehaviour
    {
        private void OnApplicationQuit()
        {
            _release();
        }
    }
}
