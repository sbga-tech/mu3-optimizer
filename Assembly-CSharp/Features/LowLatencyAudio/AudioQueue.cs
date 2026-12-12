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
        public uint Exclusive;
        public uint Rule;
        public uint Smooth;
        public uint Stalls;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Held
    {
        public uint Queue;
        public uint Rate;
        public uint Stalls;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void HeldDelegate(out Held held);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ExclusiveMsDelegate(uint milliseconds);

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

    private static ChartDelegate _chart;
    private static ExcessDelegate _excess;
    private static MixingDelegate _mixing;
    private static HeldDelegate _held;
    private static bool _inChart;
    private static bool _chartReady;
    private static bool _chartExclusive;
    private static bool _stallReported;
    private static string _exclusiveLine;
    private static bool _reportedInactive;
    private static bool _reportedSettingUnused;
    private static uint _chartQueue;
    private static Mixing _lastMixing;
    private static bool _steppedBack;

    internal static bool Start(ApplicationMU3 application, int stepsPerSecond)
    {
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3audio.dll");
            var status = module.GetFunction<StartDelegate>("mu3_audio_queue_start")((uint)stepsPerSecond);
            if (status != 0)
            {
                Debug.LogWarning(LogPrefix + Name + " is off: it could not start (0x" + status.ToString("X8") + ").");
                return false;
            }
            _chart = module.GetFunction<ChartDelegate>("mu3_audio_queue_chart");
            _excess = module.GetFunction<ExcessDelegate>("mu3_audio_queue_excess");
            _mixing = module.GetFunction<MixingDelegate>("mu3_audio_queue_mixing");
            _held = module.GetFunction<HeldDelegate>("mu3_audio_queue_held");
            module.GetFunction<ExclusiveMsDelegate>("mu3_audio_queue_exclusive_ms")((uint)Math.Max(MonoMod.LowLatencyAudioConfig.ExclusiveQueueMs, 0));
            application.gameObject.AddComponent<SongRelease>();
            return true;
        }
        catch (Exception exception)
        {
            Debug.LogWarning(LogPrefix + Name + " is off: it could not start (" + exception.Message + ").");
            return false;
        }
    }

    internal static float ChartStart()
    {
        if (_chart == null)
            return 0f;
        _chart(1, out var state);
        _inChart = true;
        _chartReady = state.Status == Status.Ready;
        if (!_chartReady)
        {
            if (_reportedInactive)
                return 0f;
            _reportedInactive = true;
            Debug.LogWarning(LogPrefix + Name + (state.Status == Status.NoWriter
                ? " has no effect: the game has no sound output."
                : " has no effect: Windows did not report the audio timing (0x" + state.PeriodResult.ToString("X8") + ")."));
            return 0f;
        }
        _chartQueue = state.Queue;
        _lastMixing = state.Mixing;
        _chartExclusive = state.Exclusive != 0;
        _stallReported = false;
        if (_chartExclusive)
            ReportExclusive(state);
        else
            ReportShared(state.Mixing);
        return state.Excess == 0 ? 0f : (float)(state.Excess + state.Period) / state.Rate;
    }

    private static string Milliseconds(uint frames, uint rate)
    {
        return (frames * 1000f / rate).ToString("0.0", CultureInfo.InvariantCulture);
    }

    private static void ReportShared(Mixing mixing)
    {
        if (MonoMod.LowLatencyAudioConfig.ExclusiveQueueMs > 0 && !_reportedSettingUnused)
        {
            _reportedSettingUnused = true;
            Debug.Log(LogPrefix + Name + ": ExclusiveQueueMs has no effect, because the game is not playing in exclusive mode.");
        }
        Report(mixing);
    }

    private static void ReportExclusive(State state)
    {
        var setting = MonoMod.LowLatencyAudioConfig.ExclusiveQueueMs;
        var waits = Milliseconds(state.Queue, state.Rate);
        string line;
        if (setting > 0)
            line = ": ExclusiveQueueMs=" + setting + ", so in exclusive mode the game's sound waits " + waits + " ms in your output device; the mod's own choice would be "
                + Milliseconds(state.Rule, state.Rate) + " ms." + (state.Queue < state.Rule ? " If the sound crackles, raise it or set it to 0." : "");
        else if (state.Smooth != 0)
            line = ": your output device does not report its steps, and Windows gives its period as " + Milliseconds(state.Period, state.Rate)
                + " ms, so in exclusive mode the game's sound waits " + waits + " ms there.";
        else
            line = ": your output device takes sound in " + Milliseconds(state.Period, state.Rate) + " ms steps, so in exclusive mode the game's sound waits "
                + waits + " ms there.";
        if (line == _exclusiveLine)
            return;
        _exclusiveLine = line;
        Debug.Log(LogPrefix + Name + line);
    }

    private static void Watch()
    {
        if (_chartExclusive && !_stallReported)
        {
            _held(out var held);
            if (held.Stalls > 0)
            {
                _stallReported = true;
                Debug.LogWarning(LogPrefix + Name + ": your output device stopped playing because the game's sound waited too little there, so it now waits "
                    + Milliseconds(held.Queue, held.Rate) + " ms.");
            }
        }
        _mixing(out var state);
        if (state.Mixing == _lastMixing)
            return;
        _lastMixing = state.Mixing;
        Report(state.Mixing);
    }

    private static void Report(Mixing mixing)
    {
        if (mixing == Mixing.QueueNotReady)
            return;
        if (mixing == Mixing.BeforeEachStep)
        {
            if (!_steppedBack)
                return;
            _steppedBack = false;
            Debug.Log(LogPrefix + Name + " is back to the shortest delay.");
            return;
        }
        if (_steppedBack)
            return;
        _steppedBack = true;
        Debug.Log(LogPrefix + Name + ": " + (ByGameVersion(mixing) ? "this version of the game cannot use" : "this PC could not keep")
            + " the shortest delay, so it uses a slightly longer one.");
    }

    private static bool ByGameVersion(Mixing mixing)
    {
        return mixing == Mixing.NotStarted || mixing == Mixing.UnknownSoundLibrary || mixing == Mixing.ServerNotFound;
    }

    [OnStateLeave(nameof(PlayMusic.EState.Play))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
    internal static void LeavePlay(PlayMusic playMusic)
    {
        if (!MonoMod.LowLatencyAudioConfig.ShortQueue)
            return;
        ChartEnd();
    }

    [OnStateEnter(nameof(PlayMusic.EState.End))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
    internal static void EnterEnd(PlayMusic playMusic)
    {
        if (!MonoMod.LowLatencyAudioConfig.ShortQueue)
            return;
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
            Debug.Log(LogPrefix + Name + ": the sound broke up briefly, so the delay is now slightly longer.");
    }

    private sealed class SongRelease : MonoBehaviour
    {
        private void Update()
        {
            if (_inChart && _chartReady)
                Watch();
            if (GameBGMPatch.Held && (_excess() == 0 || Time.realtimeSinceStartup >= GameBGMPatch.HeldUntil))
                GameBGMPatch.ReleaseHeld();
        }
    }
}
