# EnhancedExclusive

The game has its own exclusive mode. It plays the game's sound directly on your speakers or headphones, skipping the Windows mixer, so hit sounds and music come out sooner. On its own it has three problems: some devices refuse it and the game is silent, every other program goes silent while the game runs, and the game cannot be recorded. EnhancedExclusive fixes all three.

## What you need

- The game's exclusive mode turned on: `WasapiExclusive=1` under `[Sound]` in `mu3.ini`.
- VB-CABLE, a free virtual audio device by VB-Audio.
- Windows 11, to hear other programs and to record the game. On Windows 10 the game still plays in exclusive mode, but other programs are silent while it runs.

## Setting it up

1. Download VB-CABLE for Windows from [vb-audio.com/Cable](https://vb-audio.com/Cable/). Extract all files, right-click `VBCABLE_Setup_x64.exe`, choose "Run as administrator", and click "Install Driver".
2. Restart Windows.
3. Check your default devices. Installing a sound device can make it Windows' default. Open Windows' sound settings: your speakers or headphones should be the output, and your microphone the input. If either shows a CABLE device, choose yours again.
4. In `mu3.ini`, set `EnhancedExclusive=1` under `[Optimization.LowLatencyAudio]`, and `WasapiExclusive=1` under `[Sound]`.
5. Start the game. The game log says `EnhancedExclusive is on.`

VB-CABLE is donationware by VB-Audio; if you find it useful, you can support it at vb-audio.com.

## While the game runs

- Windows' sound settings show CABLE Input (VB-Audio Virtual Cable) as your output device until the game closes. This is expected: your sound still comes out of your speakers.
- Other programs, such as a browser, music or voice chat, still play on your speakers, slightly later than usual.
- A program set to play on your speakers by name, rather than on Default, cannot be heard while the game runs. The game log names it. In Windows' sound settings (Volume mixer), set its output to Default.
- Programs set to another device, for example voice chat on a headset, are not affected.
- Sound from the program you started the game with, such as a launcher, cannot be heard while the game runs.

## Volume

- The volume keys and Windows' volume slider set the volume of everything you hear, the game and other programs together.
- Your speakers' own volume, in their device properties or on the device itself, stays in effect underneath.
- Recordings are not affected by the volume keys.

## Changing or unplugging the output during play

- If you choose other speakers or headphones in Windows' sound settings, the game moves to them, and Windows' output shows CABLE Input again.
- If you choose CABLE Input yourself, or a device that cannot play the game's sound this way, EnhancedExclusive stops. Your previous output becomes Windows' output again, and the game plays normally until you restart it.
- If you unplug the output, EnhancedExclusive stops. Choose an output in Windows' sound settings.

## Recording the game

- Record CABLE Output (VB-Audio Virtual Cable) to get the game and other programs together.
- In OBS, an Application Audio Capture source for the game, or Game Capture with "Capture Audio", records the game alone.
- Recordings of the game's sound arrive about 70 ms late. In OBS, open Advanced Audio Properties and set the Sync Offset of the source that records the game's sound to about -70 ms. If OBS's Low Latency Audio Buffering Mode is on, add a Render Delay filter of about 70 ms to the game's video source instead.

## After a crash

If the game crashes, Windows' output stays on CABLE Input and you hear nothing from other programs. Open Windows' sound settings and choose your speakers or headphones again.

## Good to know

- The game follows the speaker setup chosen in Windows, stereo or surround. On stereo headphones or speakers, its centre and surround sound plays from the left and right, as it does without exclusive mode.
- Windows' and your sound driver's sound effects, such as an equalizer, bass management or loudness, do not apply to the game, so it can sound different.
- If the game and another program are both loud at the same moment, the peaks are cut off.
- A program that sends its sound in bursts, such as some lighting software, can be interrupted briefly. The game log names it.

## Turning it off

Set `EnhancedExclusive=0` under `[Optimization.LowLatencyAudio]` in `mu3.ini`. To stop using the game's exclusive mode as well, set `WasapiExclusive=0` under `[Sound]`. To remove VB-CABLE, run `VBCABLE_Setup_x64.exe` again as administrator, click "Remove Driver", and restart Windows.
