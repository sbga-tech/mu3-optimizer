using System;
using System.Globalization;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using UnityEngine;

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
    }

    private const string LogPrefix = LowLatencyAudio.LogPrefix;
    private const string Name = LowLatencyAudio.Name;
    private const float ReportAfterActiveSeconds = 5f;
    private const float GiveUpSeconds = 40f;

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

    private static string Frames(uint frames, uint rate)
    {
        return frames + " frames (" + (frames * 1000.0 / rate).ToString("0.00", CultureInfo.InvariantCulture) + " ms)";
    }

    private sealed class Reporter : MonoBehaviour
    {
        private float _started;
        private float _activeSince = -1f;

        private void Start()
        {
            _started = Time.realtimeSinceStartup;
            InvokeRepeating(nameof(Check), 1f, 1f);
        }

        private void Check()
        {
            _state(out var state);
            var now = Time.realtimeSinceStartup;
            if (state.Phase != Phase.Active)
            {
                _activeSince = -1f;
                if (now - _started < GiveUpSeconds)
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
            if (now - _activeSince < ReportAfterActiveSeconds)
                return;
            var initializer = FindObjectOfType<CriWareInitializer>();
            var steps = initializer == null ? "an unknown number of" : initializer.atomConfig.serverFrequency.ToString(CultureInfo.InvariantCulture);
            Debug.Log(LogPrefix + Name + ": audio engine period " + Frames(state.Period, state.Rate) + ", sound server "
                      + steps + " steps per second, queue " + Frames(state.Queue, state.Rate) + ".");
            Destroy(this);
        }
    }
}
