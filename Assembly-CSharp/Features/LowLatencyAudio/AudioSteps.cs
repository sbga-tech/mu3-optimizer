using System.Reflection;
using MonoMod;
using MU3.App;
using UnityEngine;
using static MU3.Mod.LowLatencyAudio.ShortQueue;

namespace MU3.Mod.LowLatencyAudio;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
internal static class AudioSteps
{
    private const int StepsPerSecond = MillisecondsPerSecond / Policy.StepMilliseconds;

    internal static int Start(ApplicationMU3 application)
    {
        var field = typeof(ApplicationMU3).GetField("_prefabCriWareLibraryInitializer", BindingFlags.Instance | BindingFlags.NonPublic);
        var prefab = field == null ? null : field.GetValue(application) as GameObject;
        var initializer = prefab == null ? null : prefab.GetComponent<CriWareInitializer>();
        if (initializer == null || initializer.atomConfig == null)
        {
            Debug.LogWarning(LogPrefix + Name + ": sound server steps unchanged: the game's sound initializer was not found.");
            return 0;
        }
        var previous = initializer.atomConfig.serverFrequency;
        initializer.atomConfig.serverFrequency = StepsPerSecond;
        Debug.Log(LogPrefix + Name + ": sound server " + StepsPerSecond + " steps per second, game default " + previous + ".");
        return StepsPerSecond;
    }
}
