using System;
using System.Runtime.InteropServices;
using MonoMod;
using MU3.App;
using MU3.Mod.Native;
using UnityEngine;

namespace MU3.Mod.UnityPlayerHooks;

/// <summary>One startup for the independently enabled player hooks; only GPU waits shut down.</summary>
internal static class PlayerHooks
{
    [Flags]
    private enum HookFlags : uint
    {
        None = 0,
        GpuWait = 1,
        JobSignal = 2,
        GraphicsJobs = 4,
        GpuSkinning = 8,
        JobWait = 16,
        JobWorkers = 32
    }

    // Match the encoded i32 statuses in Native/mu3player/src/status.zig:
    // upper 16 bits identify the hook; lower 16 bits identify its reason.
    private enum PlayerStatus
    {
        Success = 0,
        GpuUnsupported = 0x00010001,
        GpuAlreadyInitialized = 0x00010002,
        GpuInvalidPlayerImage = 0x00010003,
        GpuTargetResolutionFailed = 0x00010004,
        GpuMinHookFailed = 0x00010005,
        GpuHookFailed = 0x00010006,
        GpuTlsAllocationFailed = 0x00010007,
        GpuShutdownFailed = 0x00010008,
        JobUnsupported = 0x00020001,
        JobAlreadyAttempted = 0x00020002,
        JobInvalidPlayerImage = 0x00020003,
        JobTargetResolutionFailed = 0x00020004,
        JobMinHookFailed = 0x00020005,
        JobHookFailed = 0x00020006,
        GraphicsJobsUnsupported = 0x00030001,
        GraphicsJobsAlreadyAttempted = 0x00030002,
        GraphicsJobsInvalidPlayerImage = 0x00030003,
        GraphicsJobsTargetResolutionFailed = 0x00030004,
        GraphicsJobsMinHookFailed = 0x00030005,
        GraphicsJobsHookFailed = 0x00030006,
        GraphicsJobsDeviceUnavailable = 0x00030007,
        GpuSkinningUnsupported = 0x00040001,
        GpuSkinningAlreadyAttempted = 0x00040002,
        GpuSkinningInvalidPlayerImage = 0x00040003,
        GpuSkinningTargetResolutionFailed = 0x00040004,
        GpuSkinningSettingsUnavailable = 0x00040005,
        JobWaitUnsupported = 0x00050001,
        JobWaitAlreadyAttempted = 0x00050002,
        JobWaitInvalidPlayerImage = 0x00050003,
        JobWaitTargetResolutionFailed = 0x00050004,
        JobWaitMinHookFailed = 0x00050005,
        JobWaitHookFailed = 0x00050006,
        JobWaitFewProcessors = 0x00050007,
        JobWorkersUnsupported = 0x00060001,
        JobWorkersAlreadyAttempted = 0x00060002,
        JobWorkersInvalidPlayerImage = 0x00060003,
        JobWorkersTargetResolutionFailed = 0x00060004,
        JobWorkersMinHookFailed = 0x00060005,
        JobWorkersHookFailed = 0x00060006,
        JobWorkersQueueUnavailable = 0x00060007,
        JobWorkersEventFailed = 0x00060008,
        InvalidFeature = 0x00000001
    }

    private const string LogPrefix = "[Steroid][UnityPlayerHooks] ";

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate PlayerStatus InitDelegate(HookFlags feature);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate PlayerStatus ShutdownDelegate();

    [StructLayout(LayoutKind.Sequential)]
    private struct WorkerCounts
    {
        public uint Started;
        public uint Active;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate PlayerStatus JobWorkersDelegate(uint shrink, out WorkerCounts counts);

    private static readonly object Sync = new object();
    private static bool _started;
    private static bool _gpuInitialized;
    private static bool _finished;
    private static ShutdownDelegate _shutdown;
    private static Host _host;

    [OnStateEnter(nameof(ApplicationMU3.EState.WaitAMDaemonReady))]
    [MonoModIfFlag(nameof(PatchConfig.UnityPlayerHooks))]
    internal static void TryStart(ApplicationMU3 application)
    {
        var flags = (MonoMod.UnityPlayerHooksConfig.GpuFenceWait ? HookFlags.GpuWait : HookFlags.None)
            | (MonoMod.UnityPlayerHooksConfig.JobSignalBatching ? HookFlags.JobSignal : HookFlags.None)
            | (MonoMod.UnityPlayerHooksConfig.GraphicsJobs ? HookFlags.GraphicsJobs : HookFlags.None)
            | (MonoMod.UnityPlayerHooksConfig.GpuSkinning ? HookFlags.GpuSkinning : HookFlags.None)
            | (MonoMod.UnityPlayerHooksConfig.MainThreadJobSpin ? HookFlags.JobWait : HookFlags.None)
            | (MonoMod.UnityPlayerHooksConfig.DynamicJobWorkers ? HookFlags.JobWorkers : HookFlags.None);
        if (flags == HookFlags.None)
            return;
        lock (Sync)
        {
            if (_started)
                return;
            _started = true;
        }

        try
        {
            Start(flags, application.gameObject);
        }
        catch (Exception exception)
        {
            Debug.LogError(LogPrefix + "activation failed: " + exception);
            if (_gpuInitialized)
                Finish("activation-error");
        }
    }

    private static void Start(HookFlags flags, GameObject hostObject)
    {
        var module = ModulesRegistry.LoadLibrary("mu3player.dll");
        var init = module.GetFunction<InitDelegate>("mu3_player_init");
        if ((flags & HookFlags.GpuWait) != HookFlags.None)
            _shutdown = module.GetFunction<ShutdownDelegate>("mu3_player_shutdown");

        if ((flags & HookFlags.JobSignal) != HookFlags.None)
            ReportJobSignal(init(HookFlags.JobSignal));
        if ((flags & HookFlags.JobWait) != HookFlags.None)
            ReportJobWait(init(HookFlags.JobWait));
        if ((flags & HookFlags.JobWorkers) != HookFlags.None)
            StartJobWorkers(module.GetFunction<JobWorkersDelegate>("mu3_player_job_workers"));
        // Must run on the main thread: native init records its device as the one whose deletes stay immediate.
        if ((flags & HookFlags.GraphicsJobs) != HookFlags.None)
            ReportGraphicsJobs(init(HookFlags.GraphicsJobs));
        if ((flags & HookFlags.GpuSkinning) != HookFlags.None)
            ReportGpuSkinning(init(HookFlags.GpuSkinning));
        if ((flags & HookFlags.GpuWait) != HookFlags.None)
            StartGpuWait(init(HookFlags.GpuWait), hostObject);
    }

    private static void ReportJobSignal(PlayerStatus status)
    {
        if (status != PlayerStatus.Success)
            Debug.LogWarning(LogPrefix + "JobSignalBatching native init returned " + status
                + " (0x" + ((int)status).ToString("X8") + "); original signal behavior preserved.");
    }

    private static void ReportJobWait(PlayerStatus status)
    {
        const string name = nameof(MonoMod.UnityPlayerHooksConfig.MainThreadJobSpin);
        if (status == PlayerStatus.JobWaitFewProcessors)
            Debug.Log(LogPrefix + name + " off: the game can use fewer than 4 logical processors.");
        else if (status != PlayerStatus.Success)
            Debug.LogWarning(LogPrefix + name + " native init returned " + status
                + " (0x" + ((int)status).ToString("X8") + "); the main thread sleeps on job waits as before.");
    }

    private static void StartJobWorkers(JobWorkersDelegate start)
    {
        const string name = nameof(MonoMod.UnityPlayerHooksConfig.DynamicJobWorkers);
        string unsupported;
        try
        {
            unsupported = CpuLayout.Unsupported();
        }
        catch (Exception exception)
        {
            Debug.LogError(LogPrefix + name + " could not read the processor layout; all job workers kept: " + exception);
            return;
        }

        var status = start(unsupported == null ? 1u : 0u, out var counts);
        if (status != PlayerStatus.Success)
            Debug.LogWarning(LogPrefix + name + " native init returned " + status
                + " (0x" + ((int)status).ToString("X8") + "); all job workers kept.");
        else if (counts.Active < counts.Started)
            Debug.Log(LogPrefix + name + " job workers: " + counts.Active + " of " + counts.Started + " active.");
        else if (unsupported != null)
            Debug.Log(LogPrefix + name + " job workers: all " + counts.Started + " kept: " + unsupported + ".");
        else
            Debug.Log(LogPrefix + name + " job workers: all " + counts.Started + " kept (4 or fewer logical processors).");
    }

    private static void ReportGraphicsJobs(PlayerStatus status)
    {
        if (status != PlayerStatus.Success)
            Debug.LogWarning(LogPrefix + "GraphicsJobs native init returned " + status
                + " (0x" + ((int)status).ToString("X8") + "); graphics jobs not switched on.");
    }

    private static void ReportGpuSkinning(PlayerStatus status)
    {
        if (status != PlayerStatus.Success)
            Debug.LogWarning(LogPrefix + "GpuSkinning native init returned " + status
                + " (0x" + ((int)status).ToString("X8") + "); CPU skinning kept.");
    }

    private static void StartGpuWait(PlayerStatus status, GameObject hostObject)
    {
        if (status != PlayerStatus.Success)
        {
            Debug.LogWarning(LogPrefix + "GpuFenceWait native init returned " + status
                + " (0x" + ((int)status).ToString("X8") + "); original GPU wait preserved.");
            return;
        }

        _gpuInitialized = true;
        AttachHost(hostObject);
    }

    private static void AttachHost(GameObject hostObject)
    {
        if (hostObject == null)
        {
            hostObject = new GameObject("GpuFenceWait");
            UnityEngine.Object.DontDestroyOnLoad(hostObject);
        }

        _host = hostObject.GetComponent<Host>();
        if (_host == null)
            _host = hostObject.AddComponent<Host>();
    }

    private static void Finish(string reason)
    {
        if (_finished)
            return;
        _finished = true;
        if (_host != null)
            _host.enabled = false;

        if (!_gpuInitialized)
            return;

        try
        {
            var rc = _shutdown();
            if (rc != PlayerStatus.Success)
                Debug.LogError(LogPrefix + "GpuFenceWait native shutdown returned " + rc
                    + " (0x" + ((int)rc).ToString("X8") + ") during " + reason);
        }
        catch (Exception exception)
        {
            Debug.LogError(LogPrefix + "GpuFenceWait native shutdown failed during "
                + reason + ": " + exception);
        }
        _gpuInitialized = false;
    }

    private sealed class Host : MonoBehaviour
    {
        private void OnApplicationQuit() { Finish("quit"); }
        private void OnDestroy() { Finish("destroy"); }
    }
}
