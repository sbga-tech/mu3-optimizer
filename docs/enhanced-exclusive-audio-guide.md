# EnhancedExclusive

Exclusive mode gives the game sole use of your speakers or headphones. Depending on your device and driver, it can reduce the delay you hear. `EnhancedExclusive` helps the game work with more devices and lets you use VB-CABLE to hear other programs and record the game.

## What you need

- The game's exclusive mode turned on: `WasapiExclusive=1` under `[Sound]` in `mu3.ini`.
- To hear other programs on the same speakers and record the game, you need Windows 11 and VB-CABLE, a virtual audio device from VB-Audio. Without them, the game can still use exclusive mode on compatible devices, but other programs can lose sound on those speakers.

## Setting it up

1. Download VB-CABLE for Windows from [vb-audio.com/Cable](https://vb-audio.com/Cable/). Extract all files, right-click `VBCABLE_Setup_x64.exe`, choose "Run as administrator", and click "Install Driver".
2. Restart Windows.
3. Check your default devices. Installing a sound device can make it Windows' default. Open Windows' sound settings: your speakers or headphones should be the output, and your microphone the input. If either shows a CABLE device, choose yours again.
4. In `mu3.ini`, set `EnhancedExclusive=1` under `[Optimization.LowLatencyAudio]`, and `WasapiExclusive=1` under `[Sound]`.
5. Start the game. The game log says `EnhancedExclusive is on.`

VB-CABLE is donationware by VB-Audio; if you find it useful, you can support it at vb-audio.com.

## While the game runs

- With VB-CABLE active, Windows shows CABLE Input (VB-Audio Virtual Cable) as the default output until the game closes. The game still plays on your speakers.
- Programs that follow the default output can play through the same speakers, with some extra delay.
- If a program goes silent, set its output to Default in the Windows volume mixer and restart that program if needed. A program that tries to use your speakers directly cannot share them with the game.
- Programs set to another device, for example voice chat on a headset, are not affected.
- Sound from the program you started the game with, such as a launcher, cannot be heard while the game runs.

## Volume

- The volume keys and Windows' volume slider set the volume of everything you hear, the game and other programs together.
- Your speakers' own volume, in their device properties or on the device itself, stays in effect underneath.
- Recordings are not affected by the volume keys.

## Changing or unplugging the output during play

- Choose the speakers or headphones you want in Windows' sound settings. Playback may pause briefly while the game switches devices. Windows will show CABLE Input again if the switch succeeds.
- If the new device cannot play the game in exclusive mode, check the game log and the Windows default output. Restart the game to try exclusive mode again.
- If you unplug the output, EnhancedExclusive stops. Choose an output in Windows' sound settings.

## Recording the game

- Record CABLE Output (VB-Audio Virtual Cable) to get the game and other programs together.
- In OBS, an Application Audio Capture source for the game, or Game Capture with "Capture Audio", records the game alone.
- Check a short recording before adjusting sync. If the game audio is late in OBS, open Advanced Audio Properties and set a negative Sync Offset on the game audio source. For example, try `-70 ms` if the sound is 70 ms late. With Low Latency Audio Buffering Mode on, delay the game video by the same amount with a Render Delay filter instead. An offset on CABLE Output affects every program recorded through it.

## After a crash

If Windows still shows CABLE Input after the game closes or crashes, open sound settings and choose your speakers or headphones again.

## Good to know

- The game follows the speaker setup chosen in Windows, stereo or surround. On stereo headphones or speakers, its centre and surround sound plays from the left and right, as it does without exclusive mode.
- Windows' and your sound driver's sound effects, such as an equalizer, bass management or loudness, do not apply to the game, so it can sound different.
- If the game and another program are both loud at the same moment, the peaks are cut off.
- A program that sends its sound in bursts, such as some lighting software, can be interrupted briefly. The game log names it.

## Turning it off

Set `EnhancedExclusive=0` under `[Optimization.LowLatencyAudio]` in `mu3.ini`. To stop using the game's exclusive mode as well, set `WasapiExclusive=0` under `[Sound]`. To remove VB-CABLE, run `VBCABLE_Setup_x64.exe` again as administrator, click "Remove Driver", and restart Windows.
