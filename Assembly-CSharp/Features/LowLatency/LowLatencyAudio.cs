using MonoMod;
using MU3.App;
using MU3.Util;
using UnityEngine;

namespace MU3.Mod.LowLatency;

[MonoModIfFlag(nameof(PatchConfig.LowLatency))]
internal static class LowLatencyAudio
{
    internal const string LogPrefix = "[Steroid][LowLatency] ";
    internal const string Name = nameof(MonoMod.LowLatencyConfig.LowLatencyAudio);

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatency))]
    internal static void Start(ApplicationMU3 application)
    {
        if (!MonoMod.LowLatencyConfig.LowLatencyAudio)
            return;
        if (Singleton<MU3.Sys.System>.instance.config.isWasapiExclusive)
        {
            Debug.Log(LogPrefix + Name + " not active: the game's sound uses exclusive mode ([Sound] WasapiExclusive=1).");
            return;
        }
        AudioSteps.Start(application);
        AudioPeriod.Start(application);
        AudioQueue.Start(application);
    }
}
