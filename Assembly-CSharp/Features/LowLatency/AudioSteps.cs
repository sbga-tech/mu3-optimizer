using System.Reflection;
using MonoMod;
using MU3.App;
using UnityEngine;

namespace MU3.Mod.LowLatency;

[MonoModIfFlag(nameof(PatchConfig.LowLatency))]
internal static class AudioSteps
{
    private const int StepsPerSecond = 500;

    private const string LogPrefix = LowLatencyAudio.LogPrefix;
    private const string Name = LowLatencyAudio.Name;

    internal static void Start(ApplicationMU3 application)
    {
        var field = typeof(ApplicationMU3).GetField("_prefabCriWareLibraryInitializer", BindingFlags.Instance | BindingFlags.NonPublic);
        var prefab = field == null ? null : field.GetValue(application) as GameObject;
        var initializer = prefab == null ? null : prefab.GetComponent<CriWareInitializer>();
        if (initializer == null || initializer.atomConfig == null)
        {
            Debug.LogWarning(LogPrefix + Name + ": sound server steps unchanged: the game's sound initializer was not found.");
            return;
        }
        var previous = initializer.atomConfig.serverFrequency;
        initializer.atomConfig.serverFrequency = StepsPerSecond;
        Debug.Log(LogPrefix + Name + ": sound server " + StepsPerSecond + " steps per second, game default " + previous + ".");
    }
}
