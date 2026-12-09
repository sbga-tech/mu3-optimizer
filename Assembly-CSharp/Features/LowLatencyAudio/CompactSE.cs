using System;
using System.Collections.Generic;
using MonoMod;
using MU3.App;
using MU3.Notes;
using MU3.Sound;
using UnityEngine;

namespace MU3.Mod.LowLatencyAudio;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
internal static class CompactSE
{
    private const string LogPrefix = "[Steroid][LowLatencyAudio] ";
    private const string Name = nameof(MonoMod.LowLatencyAudioConfig.CompactSE);
    private const double LargestSeekOvershootMilliseconds = 2.05;

    private static readonly Dictionary<int, double> FirstAudibleMilliseconds = new()
    {
        [941] = 16.000, [948] = 16.229, [2] = 16.229,
        [946] = 16.208, [953] = 16.208, [33] = 16.208,
        [943] = 16.125, [950] = 16.104, [30] = 16.104,
        [945] = 16.083, [952] = 16.062, [32] = 16.062,
        [942] = 16.000, [949] = 16.000, [29] = 16.000,
        [944] = 16.000, [951] = 16.000, [31] = 16.000,
    };

    private static Dictionary<int, int> _startMilliseconds;
    private static int _noteDepth;
    private static bool _tapAlone;

    internal static int PendingStartMilliseconds { get; private set; }

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
    internal static void Start(ApplicationMU3 application)
    {
        if (!MonoMod.LowLatencyAudioConfig.CompactSE)
            return;
        _startMilliseconds = new Dictionary<int, int>(FirstAudibleMilliseconds.Count);
        foreach (var cue in FirstAudibleMilliseconds)
            _startMilliseconds[cue.Key] = (int)Math.Floor(cue.Value - LargestSeekOvershootMilliseconds);
        Debug.Log(LogPrefix + Name + " is on.");
    }

    internal static void EnterNote(NoteType note)
    {
        _tapAlone = _noteDepth == 0 && note == NoteType.Tap;
        _noteDepth++;
    }

    internal static void LeaveNote()
    {
        _noteDepth--;
        _tapAlone = false;
    }

    internal static void Request(int cue)
    {
        PendingStartMilliseconds = _tapAlone && _startMilliseconds != null && _startMilliseconds.TryGetValue(cue, out var start) ? start : 0;
    }

    internal static void Clear()
    {
        PendingStartMilliseconds = 0;
    }
}

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
[MonoModPatch("global::MU3.Notes.NotesManager")]
public class CompactSENotesManagerPatch : NotesManager
{
    private extern void orig_playNoteSE(Judge result, NoteType note);

    public void playNoteSE(Judge result, NoteType note)
    {
        if (!MonoMod.LowLatencyAudioConfig.CompactSE)
        {
            orig_playNoteSE(result, note);
            return;
        }
        CompactSE.EnterNote(note);
        try
        {
            orig_playNoteSE(result, note);
        }
        finally
        {
            CompactSE.LeaveNote();
        }
    }
}

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
[MonoModPatch("global::MU3.Sound.SoundManager")]
public class CompactSESoundManagerPatch : SoundManager
{
    private extern HandleInfo orig_playVolume(ACBData acbData, int mu3id, bool isLoop, float volume);

    public HandleInfo playVolume(ACBData acbData, int mu3id, bool isLoop, float volume)
    {
        if (!MonoMod.LowLatencyAudioConfig.CompactSE)
            return orig_playVolume(acbData, mu3id, isLoop, volume);
        CompactSE.Request(mu3id);
        try
        {
            return orig_playVolume(acbData, mu3id, isLoop, volume);
        }
        finally
        {
            CompactSE.Clear();
        }
    }
}

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
[MonoModPatch("global::MU3.Sound.SoundPlayer/Builder")]
public struct CompactSESoundPlayerBuilderPatch
{
    private extern void orig_play();

    [MonoModIgnore]
    public extern SoundPlayer.Builder setStartTime(int startMsec);

    public void play()
    {
        if (CompactSE.PendingStartMilliseconds > 0)
            setStartTime(CompactSE.PendingStartMilliseconds);
        orig_play();
    }
}
