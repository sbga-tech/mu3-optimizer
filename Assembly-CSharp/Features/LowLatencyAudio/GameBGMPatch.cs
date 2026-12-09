using MonoMod;
using MU3.Data;
using MU3.Game;
using UnityEngine;

namespace MU3.Mod.LowLatencyAudio;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyAudio))]
[MonoModPatch("global::MU3.Game.GameBGM")]
public class GameBGMPatch : GameBGM
{
    private static GameBGMPatch _heldPlayer;
    private static MusicData _heldMusic;
    private static int _heldStartMsec;

    internal static bool Held => _heldPlayer != null;

    internal static float HeldUntil { get; private set; }

    private extern void orig_playMusic(MusicData musicData, int startMsec);

    public void playMusic(MusicData musicData, int startMsec)
    {
        if (!MonoMod.LowLatencyAudioConfig.ShortQueue)
        {
            orig_playMusic(musicData, startMsec);
            return;
        }
        var hold = AudioQueue.ChartStart();
        if (hold <= 0f)
        {
            orig_playMusic(musicData, startMsec);
            return;
        }
        _heldPlayer = this;
        _heldMusic = musicData;
        _heldStartMsec = startMsec;
        HeldUntil = Time.realtimeSinceStartup + hold;
    }

    internal static void ReleaseHeld()
    {
        var player = _heldPlayer;
        DropHeld();
        player.orig_playMusic(_heldMusic, _heldStartMsec);
    }

    internal static void DropHeld()
    {
        _heldPlayer = null;
    }
}
