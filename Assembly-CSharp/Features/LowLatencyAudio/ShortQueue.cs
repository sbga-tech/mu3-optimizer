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

    internal static class Policy
    {
        internal const int StepMilliseconds = 2;
    }

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
    internal static void Start(ApplicationMU3 application)
    {
        if (!MonoMod.LowLatencyAudioConfig.ShortQueue)
            return;
        if (Singleton<MU3.Sys.System>.instance.config.isWasapiExclusive)
        {
            Debug.Log(LogPrefix + Name + " is off: it does not work with the game's exclusive mode ([Sound] WasapiExclusive=1).");
            return;
        }
        var stepsPerSecond = AudioSteps.Start(application);
        AudioPeriod.Start(application);
        if (stepsPerSecond == 0)
        {
            Debug.LogWarning(LogPrefix + Name + " is off: this version of the game is not supported.");
            return;
        }
        if (AudioQueue.Start(application, stepsPerSecond))
            Debug.Log(LogPrefix + Name + " is on.");
    }
}
