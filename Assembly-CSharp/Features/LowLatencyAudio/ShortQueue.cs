using System.Globalization;
using MonoMod;
using MU3.App;
using MU3.Util;
using UnityEngine;

namespace MU3.Mod.LowLatencyAudio;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
internal static class ShortQueue
{
    internal const string LogPrefix = "[Steroid][LowLatencyAudio] ";
    internal const string Name = nameof(MonoMod.LowLatencyAudioConfig.ShortQueue);
    internal const int MillisecondsPerSecond = 1000;
    internal const uint MicrosecondsPerMillisecond = 1000;

    internal static class Policy
    {
        internal const int StepMilliseconds = 2;
        internal const uint LeadReportMicroseconds = 100;
    }

    internal static string Frames(uint frames, uint rate)
    {
        return frames + " frames (" + (frames * (double)MillisecondsPerSecond / rate).ToString("0.00", CultureInfo.InvariantCulture) + " ms)";
    }

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
    internal static void Start(ApplicationMU3 application)
    {
        if (!MonoMod.LowLatencyAudioConfig.ShortQueue)
            return;
        if (Singleton<MU3.Sys.System>.instance.config.isWasapiExclusive)
        {
            Debug.Log(LogPrefix + Name + " not active: the game's sound uses exclusive mode ([Sound] WasapiExclusive=1).");
            return;
        }
        var stepsPerSecond = AudioSteps.Start(application);
        AudioPeriod.Start(application);
        AudioQueue.Start(application, stepsPerSecond);
    }
}
