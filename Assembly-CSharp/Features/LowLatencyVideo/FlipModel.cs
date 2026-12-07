using System;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using UnityEngine;

namespace MU3.Mod.LowLatencyVideo;

[MonoModIfFlag(nameof(PatchConfig.LowLatencyVideo))]
internal static class FlipModel
{
    private enum FlipModelStatus
    {
        Success = 0,
        Unsupported = 0x00060001,
        AlreadyAttempted = 0x00060002,
        InvalidPlayerImage = 0x00060003,
        TargetResolutionFailed = 0x00060004,
        NoSwapChain = 0x00060005,
        VtableProtectFailed = 0x00060006,
        Pending = 0x00060007,
        SwapChainUnreadable = 0x00060008,
        FlipChainUnavailable = 0x00060009,
        SwapChainLost = 0x0006000A,
        WaitableSwapChainFailed = 0x0006000B,
        WaitableSwapChainUnavailable = 0x0006000C
    }

    private const string LogPrefix = "[Steroid][LowLatencyVideo] ";
    private const string WaitName = nameof(MonoMod.LowLatencyVideoConfig.WaitableSwapChain);
    private const int ReportAfterFrames = 600;

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate FlipModelStatus StatusDelegate();

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate FlipModelStatus InitDelegate([MarshalAs(UnmanagedType.I1)] bool waitable);

    private static StatusDelegate _state;
    private static StatusDelegate _waitState;
    private static StatusDelegate _wait;

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.LowLatencyVideo))]
    internal static void Start(ApplicationMU3 application)
    {
        if (!MonoMod.LowLatencyVideoConfig.FlipModel)
            return;
        try
        {
            var module = ModulesRegistry.LoadLibrary("mu3video.dll");
            var waitable = MonoMod.LowLatencyVideoConfig.WaitableSwapChain && QualitySettings.vSyncCount > 0;
            var status = module.GetFunction<InitDelegate>("mu3_flip_model_init")(waitable);
            if (status != FlipModelStatus.Success)
            {
                Debug.LogWarning(LogPrefix + "flip model not active: " + Describe(status) + ".");
                return;
            }

            _state = module.GetFunction<StatusDelegate>("mu3_flip_model_state");
            if (waitable)
            {
                _waitState = module.GetFunction<StatusDelegate>("mu3_flip_model_wait_state");
                _wait = module.GetFunction<StatusDelegate>("mu3_flip_model_wait");
            }
            Screen.SetResolution(Screen.width, Screen.height, Screen.fullScreen);
            application.gameObject.AddComponent<Reporter>();
        }
        catch (Exception exception)
        {
            Debug.LogError(LogPrefix + "flip model activation failed: " + exception);
        }
    }

    private static string Describe(FlipModelStatus status)
    {
        return status + " (0x" + ((int)status).ToString("X8") + ")";
    }

    private sealed class Reporter : MonoBehaviour
    {
        private int _frames;

        private void Update()
        {
            var status = _state();
            if (status == FlipModelStatus.Pending && ++_frames < ReportAfterFrames)
                return;
            if (status == FlipModelStatus.Success)
                Debug.Log(LogPrefix + "flip model active.");
            else
                Debug.LogWarning(LogPrefix + "flip model not active: " + Describe(status) + ".");
            if (status == FlipModelStatus.Success && _waitState != null)
            {
                var waitStatus = _waitState();
                if (waitStatus == FlipModelStatus.Success)
                {
                    gameObject.AddComponent<SwapChainWaiter>();
                    Debug.Log(LogPrefix + WaitName + " active.");
                }
                else
                {
                    Debug.LogWarning(LogPrefix + WaitName + " not active: " + Describe(waitStatus) + ".");
                }
            }
            else if (status == FlipModelStatus.Success && MonoMod.LowLatencyVideoConfig.WaitableSwapChain)
            {
                Debug.Log(LogPrefix + WaitName + " off: VSync is off.");
            }
            Destroy(this);
        }
    }

    [DefaultExecutionOrder(-32001)]
    private sealed class SwapChainWaiter : MonoBehaviour
    {
        private void Update()
        {
            var status = _wait();
            if (status == FlipModelStatus.Success)
                return;
            Debug.LogWarning(LogPrefix + WaitName + " stopped: " + Describe(status) + ".");
            enabled = false;
        }
    }
}
