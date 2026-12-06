using System;
using System.Globalization;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using UnityEngine;
using static MU3.Mod.LowLatency.LowLatencyAudio;

namespace MU3.Mod.LowLatency;

[MonoModIfFlag(nameof(PatchConfig.LowLatency))]
internal static class AudioQueue
{
    private enum Phase : uint
    {
        Waiting = 0,
        Learning = 1,
        Active = 2
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct State
    {
        public Phase Phase;
        public uint Period;
        public uint Queue;
        public uint Rate;
        public uint SettleSeconds;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int StartDelegate();

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void StateDelegate(out State state);

    private static StateDelegate _state;

    internal static void Start(ApplicationMU3 application)
    {
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3latency.dll");
            var status = module.GetFunction<StartDelegate>("mu3_audio_queue_start")();
            if (status != 0)
            {
                Debug.LogWarning(LogPrefix + Name + ": queue not shortened: status 0x" + status.ToString("X8") + ".");
                return;
            }
            _state = module.GetFunction<StateDelegate>("mu3_audio_queue_state");
            application.gameObject.AddComponent<Reporter>();
        }
        catch (Exception exception)
        {
            Debug.LogError(LogPrefix + Name + ": queue activation failed: " + exception);
        }
    }

    private sealed class Reporter : MonoBehaviour
    {
        private float _started;
        private float _activeSince = -1f;

        private void Start()
        {
            _started = Time.realtimeSinceStartup;
            InvokeRepeating(nameof(Check), Policy.CheckIntervalSeconds, Policy.CheckIntervalSeconds);
        }

        private void Check()
        {
            _state(out var state);
            var now = Time.realtimeSinceStartup;
            if (state.Phase != Phase.Active)
            {
                _activeSince = -1f;
                if (now - _started < state.SettleSeconds)
                    return;
                Debug.Log(LogPrefix + Name + ": queue not shortened: " + (state.Phase == Phase.Waiting
                    ? "the game's sound output was not found."
                    : state.Period == 0
                        ? "the audio engine's period could not be measured."
                        : "the queue did not settle (audio engine period " + Frames(state.Period, state.Rate) + ")."));
                Destroy(this);
                return;
            }
            if (_activeSince < 0f)
                _activeSince = now;
            if (now - _activeSince < Policy.ReportAfterSettledSeconds)
                return;
            var initializer = FindObjectOfType<CriWareInitializer>();
            var steps = initializer == null ? "an unknown number of" : initializer.atomConfig.serverFrequency.ToString(CultureInfo.InvariantCulture);
            Debug.Log(LogPrefix + Name + ": audio engine period " + Frames(state.Period, state.Rate) + ", sound server "
                      + steps + " steps per second, queue " + Frames(state.Queue, state.Rate) + ".");
            Destroy(this);
        }
    }
}
