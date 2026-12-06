using System;
using System.Globalization;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using MU3.Sequence;
using UnityEngine;
using static MU3.Mod.LowLatency.LowLatencyAudio;

namespace MU3.Mod.LowLatency;

[MonoModIfFlag(nameof(PatchConfig.LowLatency))]
internal static class AudioQueue
{
    private enum Status : uint
    {
        NoWriter = 0,
        NoPeriod = 1,
        Ready = 2
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct State
    {
        public Status Status;
        public uint Period;
        public int PeriodResult;
        public uint Queue;
        public uint Rate;
        public uint ChartSeconds;
        public uint Excess;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int StartDelegate(uint stepsPerSecond);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ChartDelegate(uint playing, out State state);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate uint ExcessDelegate();

    private static ChartDelegate _chart;
    private static ExcessDelegate _excess;
    private static int _stepsPerSecond;
    private static bool _inChart;
    private static bool _reportedInactive;
    private static uint _reportedQueue;
    private static uint _chartQueue;

    internal static void Start(ApplicationMU3 application, int stepsPerSecond)
    {
        if (stepsPerSecond == 0)
        {
            Debug.LogWarning(LogPrefix + Name + ": queue not shortened: the sound server's step rate is unknown.");
            return;
        }
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3latency.dll");
            var status = module.GetFunction<StartDelegate>("mu3_audio_queue_start")((uint)stepsPerSecond);
            if (status != 0)
            {
                Debug.LogWarning(LogPrefix + Name + ": queue not shortened: status 0x" + status.ToString("X8") + ".");
                return;
            }
            _chart = module.GetFunction<ChartDelegate>("mu3_audio_queue_chart");
            _excess = module.GetFunction<ExcessDelegate>("mu3_audio_queue_excess");
            _stepsPerSecond = stepsPerSecond;
            application.gameObject.AddComponent<SongRelease>();
        }
        catch (Exception exception)
        {
            Debug.LogError(LogPrefix + Name + ": queue activation failed: " + exception);
        }
    }

    internal static float ChartStart()
    {
        if (_chart == null)
            return 0f;
        _chart(1, out var state);
        _inChart = true;
        if (state.Status != Status.Ready)
        {
            if (_reportedInactive)
                return 0f;
            _reportedInactive = true;
            Debug.LogWarning(LogPrefix + Name + ": queue not shortened: " + (state.Status == Status.NoWriter
                ? "the game's sound output was not found."
                : "the audio engine's period could not be read (HRESULT 0x" + state.PeriodResult.ToString("X8") + ")."));
            return 0f;
        }
        _chartQueue = state.Queue;
        if (state.Queue != _reportedQueue)
        {
            _reportedQueue = state.Queue;
            Debug.Log(LogPrefix + Name + ": audio engine period " + Frames(state.Period, state.Rate) + ", sound server "
                + _stepsPerSecond.ToString(CultureInfo.InvariantCulture) + " steps per second, queue " + Frames(state.Queue, state.Rate)
                + " from this chart on.");
        }
        return state.Excess == 0 ? 0f : (float)(state.Excess + state.Period) / state.Rate;
    }

    [OnStateLeave(nameof(PlayMusic.EState.Play))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatency))]
    internal static void LeavePlay(PlayMusic playMusic)
    {
        ChartEnd();
    }

    [OnStateEnter(nameof(PlayMusic.EState.End))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatency))]
    internal static void EnterEnd(PlayMusic playMusic)
    {
        ChartEnd();
    }

    private static void ChartEnd()
    {
        if (!_inChart)
            return;
        _inChart = false;
        GameBGMPatch.DropHeld();
        _chart(0, out var state);
        if (state.Status == Status.Ready && state.Queue > _chartQueue)
            Debug.Log(LogPrefix + Name + ": queue widened to " + Frames(state.Queue, state.Rate) + " during the chart.");
    }

    private sealed class SongRelease : MonoBehaviour
    {
        private void Update()
        {
            if (GameBGMPatch.Held && (_excess() == 0 || Time.realtimeSinceStartup >= GameBGMPatch.HeldUntil))
                GameBGMPatch.ReleaseHeld();
        }
    }
}
