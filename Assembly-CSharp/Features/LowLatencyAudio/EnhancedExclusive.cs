using System;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using UnityEngine;

namespace MU3.Mod.LowLatencyAudio;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
internal static class EnhancedExclusive
{
    private const string LogPrefix = "[Steroid][LowLatencyAudio] ";
    private const string Setting = nameof(MonoMod.LowLatencyAudioConfig.EnhancedExclusive);
    private const string GuideUrl = "https://github.com/sbga-tech/mu3-optimizer/blob/main/docs/enhanced-exclusive-audio-guide.md";
    private const string CableInput = "CABLE Input (VB-Audio Virtual Cable)";
    private const int DeviceInUse = unchecked((int)0x8889000A);
    private const int MaxText = 4096;
    private const float PollSeconds = 0.5f;
    private const float CutLogSeconds = 10f;
    private const double MsPerSecond = 1000.0;

    private enum Status : uint
    {
        Waiting = 0,
        Engaged = 1,
        SharedMode = 2,
        UnknownFormat = 3,
        FormatRefused = 4,
        WindowsTooOld = 5,
        NoCable = 6,
        NoOutput = 7,
        CableIsDefault = 8,
        CopyFailed = 9,
        DefaultSwitchFailed = 10,
        CaptureFailed = 11,
        OpenFailed = 12,
        ExclusiveOnly = 13
    }

    private enum Kind : uint
    {
        Int16 = 0,
        Int24In32 = 1,
        Float32 = 2,
        Int32 = 3,
        Int24Packed = 4
    }

    private enum SwitchFail : uint
    {
        None = 0,
        InterfaceMissing = 1,
        SetFailed = 2,
        ReadBack = 3
    }

    private enum Event : uint
    {
        None = 0,
        TargetChanged = 1,
        CableChosen = 2,
        UnusableChosen = 3,
        TargetLost = 4,
        SwitchFailed = 5
    }

    private enum Text : uint
    {
        Target = 0,
        Stayed = 1,
        Cable = 2,
        CutProgram = 3
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Format
    {
        public Kind Kind;
        public uint Channels;
        public uint Rate;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MixState
    {
        public uint Programs;
        public uint FailedPrograms;
        public uint LevelFrames;
        public uint TargetFrames;
        public uint BetweenFrames;
        public int CorrectionPpmHundredths;
        public uint SilentFrames;
        public uint DiscardedFrames;
        public uint CutFrames;
        public uint Cuts;
        public uint LargestCutFrames;
        public uint ClippedSamples;
        public int GainHundredthsOfDecibel;
        public uint Muted;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct State
    {
        public Status Status;
        public int Result;
        public uint Build;
        public Format Cri;
        public Format Device;
        public uint CableRate;
        public SwitchFail SwitchFail;
        public uint Stayed;
        public uint Engaged;
        public Event Event;
        public uint TargetChanges;
        public uint Copying;
        public int CopyLostResult;
        public int CopyLead;
        public uint CopyTarget;
        public int CopyPpmHundredths;
        public uint CopyDropped;
        public uint CopyRefills;
        public uint CopyAtLimit;
        public uint SpeakerVolumeApplied;
        public MixState Mix;
        public Status Reason;
        public uint RefusedKinds;
        public int RefusedResult;
        public uint UnlistedKinds;
        public int UnlistedResult;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int StartDelegate();

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void StateDelegate(out State state);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl, CharSet = CharSet.Unicode)]
    private delegate uint TextDelegate(Text which, StringBuilder buffer, uint capacity);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void ExitDelegate();

    private static StateDelegate _state;
    private static TextDelegate _text;
    private static ExitDelegate _exit;

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
    internal static void Start(ApplicationMU3 application)
    {
        if (!MonoMod.LowLatencyAudioConfig.EnhancedExclusive)
            return;
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3audio.dll");
            var status = module.GetFunction<StartDelegate>("mu3_audio_enhanced_start")();
            if (status != 0)
            {
                Debug.LogWarning(LogPrefix + Setting + " is off: it could not start " + Code(status) + ".");
                return;
            }
            _state = module.GetFunction<StateDelegate>("mu3_audio_enhanced_state");
            _text = module.GetFunction<TextDelegate>("mu3_audio_enhanced_text");
            _exit = module.GetFunction<ExitDelegate>("mu3_audio_enhanced_exit");
            application.gameObject.AddComponent<Watcher>();
        }
        catch (Exception exception)
        {
            Debug.LogWarning(LogPrefix + Setting + " is off: it could not start (" + exception.Message + ").");
        }
    }

    private static string Describe(Text which)
    {
        var buffer = new StringBuilder(MaxText);
        _text(which, buffer, (uint)buffer.Capacity);
        return buffer.ToString();
    }

    private static string Code(int result)
    {
        return "(0x" + result.ToString("X8") + ")";
    }

    private static void Report(State state)
    {
        switch (state.Status)
        {
            case Status.Engaged:
                Debug.Log(LogPrefix + Setting + " is on. The game plays on " + Describe(Text.Target) + ", and Windows' default output is "
                    + Describe(Text.Cable) + " until the game closes.");
                if (state.Stayed != 0)
                    Debug.LogWarning(LogPrefix + Describe(Text.Stayed) + " cannot be heard while the game runs. Set their output to Default in Windows' sound settings.");
                return;
            case Status.ExclusiveOnly:
                Debug.LogWarning(LogPrefix + (state.Reason == Status.WindowsTooOld
                    ? Setting + " is on, but other programs are silent while the game runs and the game cannot be recorded; that needs Windows 11."
                    : Setting + " is on without VB-CABLE: other programs are silent while the game runs, and the game cannot be recorded.")
                    + " Setup guide: " + GuideUrl);
                return;
            default:
                Debug.LogWarning(LogPrefix + Setting + " is off: " + Off(state));
                return;
        }
    }

    private static string Off(State state)
    {
        var target = Describe(Text.Target);
        switch (state.Status)
        {
            case Status.SharedMode:
                return "it needs [Sound] WasapiExclusive=1.";
            case Status.UnknownFormat:
                return "the game's sound settings are not supported.";
            case Status.FormatRefused:
                return target + " cannot play the game's sound in exclusive mode" + (state.RefusedResult != 0 ? " " + Code(state.RefusedResult) : "") + ".";
            case Status.NoOutput:
                return "there is no output device. Choose one in Windows' sound settings and restart the game.";
            case Status.CableIsDefault:
                return "Windows' default output is " + target + ". Choose your speakers in Windows' sound settings and restart the game. Setup guide: " + GuideUrl;
            case Status.CopyFailed:
                return CableInput + " could not be opened " + Code(state.Result) + ".";
            case Status.DefaultSwitchFailed:
                return "Windows did not let the game change the default output.";
            case Status.CaptureFailed:
                return "Windows did not let the game hear other programs " + Code(state.Result) + ".";
            case Status.OpenFailed:
                return target + (state.Result == DeviceInUse ? " is in use by another program " : " cannot play the game's sound in exclusive mode ") + Code(state.Result) + ".";
            default:
                return "it could not start " + Code(state.Result) + ".";
        }
    }

    private static string Changed(Event change, int result)
    {
        var target = Describe(Text.Target);
        switch (change)
        {
            case Event.TargetChanged:
                return target + " is now the game's output.";
            case Event.CableChosen:
                return Setting + " stopped: " + CableInput + " cannot be the game's output. Windows' default output is back on " + target + ".";
            case Event.UnusableChosen:
                return Setting + " stopped: the chosen output cannot play the game's sound in exclusive mode. Windows' default output is back on " + target + ".";
            case Event.TargetLost:
                return target + " was disconnected. Choose an output in Windows' sound settings.";
            case Event.SwitchFailed:
                return Setting + " stopped: Windows did not let the game change the default output, which is now " + target + ".";
            default:
                return Setting + " stopped: " + target + (result == DeviceInUse ? " is in use by another program " + Code(result) + "." : " could not be opened again.")
                    + " Windows' default output is back on it.";
        }
    }

    private sealed class Watcher : MonoBehaviour
    {
        private Status _status = Status.Waiting;
        private uint _changes;
        private bool _stopped;
        private bool _copyLost;
        private float _next;
        private uint _cuts;
        private uint _cutFrames;
        private float _nextCutLog;

        private void Update()
        {
            if (Time.realtimeSinceStartup < _next)
                return;
            _next = Time.realtimeSinceStartup + PollSeconds;
            _state(out var state);
            if (state.Status != _status)
            {
                _status = state.Status;
                Report(state);
            }
            if (_status != Status.Engaged)
                return;
            if (state.TargetChanges != _changes)
            {
                _changes = state.TargetChanges;
                Debug.Log(LogPrefix + Changed(Event.TargetChanged, state.Result));
            }
            if (!_stopped && state.Engaged == 0)
            {
                _stopped = true;
                Debug.LogWarning(LogPrefix + Changed(state.Event, state.Result));
            }
            if (!_copyLost && !_stopped && state.Copying == 0)
            {
                _copyLost = true;
                Debug.LogWarning(LogPrefix + "The game can no longer be recorded through " + Describe(Text.Cable) + " " + Code(state.CopyLostResult) + ".");
            }
            if (state.Mix.Cuts != _cuts && Time.realtimeSinceStartup >= _nextCutLog)
            {
                var program = Describe(Text.CutProgram);
                var ms = (state.Mix.CutFrames - _cutFrames) * MsPerSecond / Math.Max(state.CableRate, 1u);
                Debug.LogWarning(LogPrefix + (program.Length > 0 ? program : "Another program") + "'s sound was interrupted for "
                    + ms.ToString("0", CultureInfo.InvariantCulture) + " ms.");
                _cuts = state.Mix.Cuts;
                _cutFrames = state.Mix.CutFrames;
                _nextCutLog = Time.realtimeSinceStartup + CutLogSeconds;
            }
        }

        private void OnApplicationQuit()
        {
            _stopped = true;
            _exit();
        }
    }
}
