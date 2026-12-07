using System;
using System.Globalization;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using MU3.Sequence;
using UnityEngine;
using static MU3.Mod.LowLatencyAudio.ShortQueue;

namespace MU3.Mod.LowLatencyAudio;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
internal static class AudioQueue
{
    private enum Status : uint
    {
        NoWriter = 0,
        NoPeriod = 1,
        Ready = 2
    }

    private enum Mixing : uint
    {
        BeforeEachStep = 0,
        NotStarted = 1,
        StreamNotEventDriven = 2,
        UnknownSoundLibrary = 3,
        ServerNotFound = 4,
        NoEngineSignal = 5,
        Late = 6,
        QueueNotReady = 7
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
        public Mixing Mixing;
        public uint LeadMicroseconds;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int StartDelegate(uint stepsPerSecond);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ChartDelegate(uint playing, out State state);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate uint ExcessDelegate();

    [StructLayout(LayoutKind.Sequential)]
    private struct MixingState
    {
        public Mixing Mixing;
        public uint LeadMicroseconds;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void MixingDelegate(out MixingState state);

    [StructLayout(LayoutKind.Sequential)]
    private struct Bursts
    {
        public uint WorstLateMicroseconds;
        public uint WorstTookMicroseconds;
        public int LeastLeftMicroseconds;
        public uint ShortSteps;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void BurstsDelegate(out Bursts bursts);

    [StructLayout(LayoutKind.Sequential)]
    private struct Handover
    {
        public uint Count;
        public uint Passes;
        public uint TookMicroseconds;
        public uint LongestPassMicroseconds;
        public int QueuedFrames;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void HandoversDelegate(out Handover handover);

    private static ChartDelegate _chart;
    private static ExcessDelegate _excess;
    private static MixingDelegate _mixing;
    private static BurstsDelegate _bursts;
    private static HandoversDelegate _handovers;
    private static uint _reportedHandovers;
    private static uint _rate;
    private static bool _drivenThisChart;
    private static int _stepsPerSecond;
    private static bool _inChart;
    private static bool _chartReady;
    private static bool _reportedInactive;
    private static uint _reportedQueue;
    private static uint _chartQueue;
    private static Mixing _lastMixing;
    private static uint _reportedLead;
    private static uint _reportedFallbacks;

    internal static void Start(ApplicationMU3 application, int stepsPerSecond)
    {
        if (stepsPerSecond == 0)
        {
            Debug.LogWarning(LogPrefix + Name + ": queue not shortened: the sound server's step rate is unknown.");
            return;
        }
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3audio.dll");
            var status = module.GetFunction<StartDelegate>("mu3_audio_queue_start")((uint)stepsPerSecond);
            if (status != 0)
            {
                Debug.LogWarning(LogPrefix + Name + ": queue not shortened: status 0x" + status.ToString("X8") + ".");
                return;
            }
            _chart = module.GetFunction<ChartDelegate>("mu3_audio_queue_chart");
            _excess = module.GetFunction<ExcessDelegate>("mu3_audio_queue_excess");
            _mixing = module.GetFunction<MixingDelegate>("mu3_audio_queue_mixing");
            _bursts = module.GetFunction<BurstsDelegate>("mu3_audio_queue_bursts");
            _handovers = module.GetFunction<HandoversDelegate>("mu3_audio_queue_handovers");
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
        _chartReady = state.Status == Status.Ready;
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
        _rate = state.Rate;
        _lastMixing = state.Mixing;
        _drivenThisChart = state.Mixing == Mixing.BeforeEachStep;
        if (state.Mixing == Mixing.BeforeEachStep)
        {
            _reportedQueue = 0;
            if (LeadChanged(state.LeadMicroseconds))
                Debug.Log(LogPrefix + Name + ": audio engine period " + Frames(state.Period, state.Rate) + ", sound mixed "
                    + Milliseconds(state.LeadMicroseconds) + " before each audio engine step from this chart on.");
        }
        else if (state.Queue != _reportedQueue)
        {
            _reportedQueue = state.Queue;
            Debug.Log(LogPrefix + Name + ": audio engine period " + Frames(state.Period, state.Rate) + ", sound server "
                + _stepsPerSecond.ToString(CultureInfo.InvariantCulture) + " steps per second, queue " + Frames(state.Queue, state.Rate)
                + " from this chart on.");
        }
        ReportFallback(state.Mixing, state.LeadMicroseconds);
        return state.Excess == 0 ? 0f : (float)(state.Excess + state.Period) / state.Rate;
    }

    private static bool LeadChanged(uint leadMicroseconds)
    {
        var lead = leadMicroseconds / Policy.LeadReportMicroseconds;
        if (lead == _reportedLead)
            return false;
        _reportedLead = lead;
        return true;
    }

    private static void Watch()
    {
        _mixing(out var state);
        if (state.Mixing != _lastMixing)
        {
            var was = _lastMixing;
            _lastMixing = state.Mixing;
            if (was == Mixing.BeforeEachStep)
                Debug.Log(LogPrefix + Name + ": sound no longer mixed just before each audio engine step: "
                    + Why(state.Mixing, state.LeadMicroseconds) + "; the queue took over.");
            else if (state.Mixing == Mixing.BeforeEachStep)
            {
                _drivenThisChart = true;
                LeadChanged(state.LeadMicroseconds);
                Debug.Log(LogPrefix + Name + ": sound mixed " + Milliseconds(state.LeadMicroseconds)
                    + " before each audio engine step again.");
            }
            return;
        }
        if (state.Mixing == Mixing.BeforeEachStep && LeadChanged(state.LeadMicroseconds))
            Debug.Log(LogPrefix + Name + ": sound now mixed " + Milliseconds(state.LeadMicroseconds) + " before each audio engine step.");
    }

    private static void ReportFallback(Mixing mixing, uint leadMicroseconds)
    {
        if (mixing == Mixing.BeforeEachStep || mixing == Mixing.QueueNotReady)
            return;
        var bit = 1u << (int)mixing;
        if ((_reportedFallbacks & bit) != 0)
            return;
        _reportedFallbacks |= bit;
        _reportedLead = 0;
        Debug.Log(LogPrefix + Name + ": sound not mixed just before each audio engine step: " + Why(mixing, leadMicroseconds) + "; the queue applies.");
    }

    private static string Why(Mixing mixing, uint leadMicroseconds)
    {
        switch (mixing)
        {
            case Mixing.NotStarted:
                return "the game's sound output did not open through the mod";
            case Mixing.StreamNotEventDriven:
                return "the game's sound output could not be set to follow the audio engine's steps";
            case Mixing.UnknownSoundLibrary:
                return "the game's sound library (cri_ware_unity.dll) is not the version this was built for";
            case Mixing.ServerNotFound:
                return "the sound library's mixing thread was not found";
            case Mixing.NoEngineSignal:
                return "the audio engine stopped signalling its steps";
            case Mixing.Late:
                return "the sound library's mixing woke too late (it would need " + Milliseconds(leadMicroseconds) + " ahead)";
            default:
                return "status " + ((uint)mixing).ToString(CultureInfo.InvariantCulture);
        }
    }

    private static string Milliseconds(uint microseconds)
    {
        return (microseconds / (double)MicrosecondsPerMillisecond).ToString("0.0", CultureInfo.InvariantCulture) + " ms";
    }

    [OnStateLeave(nameof(PlayMusic.EState.Play))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
    internal static void LeavePlay(PlayMusic playMusic)
    {
        ChartEnd();
    }

    [OnStateEnter(nameof(PlayMusic.EState.End))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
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
        if (_chartReady)
            Watch();
        _chart(0, out var state);
        if (state.Status == Status.Ready && state.Queue > _chartQueue)
            Debug.Log(LogPrefix + Name + ": queue widened to " + Frames(state.Queue, state.Rate) + " during the chart.");
        if (!_drivenThisChart)
            return;
        _bursts(out var bursts);
        Debug.Log(LogPrefix + Name + ": this chart's mixing woke up to " + PreciseMilliseconds(bursts.WorstLateMicroseconds) + " late, took up to "
            + PreciseMilliseconds(bursts.WorstTookMicroseconds) + ", finished at least " + PreciseMilliseconds(bursts.LeastLeftMicroseconds)
            + " before an audio engine step, and was short at " + bursts.ShortSteps.ToString(CultureInfo.InvariantCulture) + " steps.");
    }

    private static string PreciseMilliseconds(long microseconds)
    {
        return (microseconds / (double)MicrosecondsPerMillisecond).ToString("0.00", CultureInfo.InvariantCulture) + " ms";
    }

    private static void ReportHandover()
    {
        _handovers(out var handover);
        if (handover.Count == _reportedHandovers)
            return;
        _reportedHandovers = handover.Count;
        Debug.Log(LogPrefix + Name + ": mixing handed back to the sound library's own timing with " + Frames((uint)Math.Max(0, handover.QueuedFrames), _rate)
            + " queued, after " + handover.Passes.ToString(CultureInfo.InvariantCulture) + " mixing passes in " + PreciseMilliseconds(handover.TookMicroseconds)
            + " (longest pass " + PreciseMilliseconds(handover.LongestPassMicroseconds) + ").");
    }

    private sealed class SongRelease : MonoBehaviour
    {
        private void Update()
        {
            if (_inChart && _chartReady)
                Watch();
            if (_drivenThisChart)
                ReportHandover();
            if (GameBGMPatch.Held && (_excess() == 0 || Time.realtimeSinceStartup >= GameBGMPatch.HeldUntil))
                GameBGMPatch.ReleaseHeld();
        }
    }
}
