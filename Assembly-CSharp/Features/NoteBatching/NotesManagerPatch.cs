using System.Collections.Generic;
using MonoMod;
using MU3.Notes;
using UnityEngine;

namespace MU3.Mod.NoteBatching;

[MonoModIfFlag(nameof(PatchConfig.NoteBatching))]
[MonoModPatch("global::MU3.Notes.NotesManager")]
public class NotesManagerPatch : NotesManager
{
    // rqBase → (material + mesh key → instanced material).
    private Dictionary<int, Dictionary<int, Material>> _instancedMaterials;

    private Dictionary<int, Dictionary<int, int>> _layerOffsets;

    // Uses (noteType << 16 | index) to avoid collisions across NotesCache pools.
    private HashSet<int> _processedItems;

    private HashSet<int> _mirrorApplied;

    [MonoModIgnore] private NotesCacheList _noteCacheList;

    // Returns true and sets rq for note types whose render queue is
    // reassigned by the optimization. Other types keep their original queue.
    private static bool getOptimalRenderQueue(NoteModel.Type noteType, out int rq)
    {
        // Tap End should be below other notes in case it masks them.
        // Tap (2DNotes) and Wall (TransparentCutout) must use different queues
        // because mixing them destroys GPU instancing. Flick uses two materials,
        // so it also needs a separate queue from Tap.
        switch (noteType)
        {
            case NoteModel.Type.TapEndR:
            case NoteModel.Type.TapEndB:
            case NoteModel.Type.TapEndG:
            case NoteModel.Type.TapEndRA:
            case NoteModel.Type.TapEndGA:
            case NoteModel.Type.TapEndW:
            case NoteModel.Type.TapEndK:
                rq = 2550;
                return true;

            case NoteModel.Type.KnockLEndV:
            case NoteModel.Type.KnockREndV:
            case NoteModel.Type.KnockLEndP:
            case NoteModel.Type.KnockREndP:
            case NoteModel.Type.KnockLEndW:
            case NoteModel.Type.KnockREndW:
            case NoteModel.Type.KnockLEndK:
            case NoteModel.Type.KnockREndK:
                rq = 2560;
                return true;

            case NoteModel.Type.TapR:
            case NoteModel.Type.TapB:
            case NoteModel.Type.TapG:
            case NoteModel.Type.TapRA:
            case NoteModel.Type.TapGA:
            case NoteModel.Type.TapW:
            case NoteModel.Type.TapK:
            case NoteModel.Type.ExR:
            case NoteModel.Type.ExB:
            case NoteModel.Type.ExG:
            case NoteModel.Type.ExRA:
            case NoteModel.Type.ExGA:
            case NoteModel.Type.ExW:
            case NoteModel.Type.ExK:
                rq = 2600;
                return true;

            case NoteModel.Type.KnockLV:
            case NoteModel.Type.KnockRV:
            case NoteModel.Type.KnockLP:
            case NoteModel.Type.KnockRP:
            case NoteModel.Type.KnockLW:
            case NoteModel.Type.KnockRW:
            case NoteModel.Type.KnockLK:
            case NoteModel.Type.KnockRK:
            case NoteModel.Type.ExKnockLV:
            case NoteModel.Type.ExKnockRV:
            case NoteModel.Type.ExKnockLP:
            case NoteModel.Type.ExKnockRP:
            case NoteModel.Type.KnockHLV:
            case NoteModel.Type.KnockHRV:
            case NoteModel.Type.KnockHLP:
            case NoteModel.Type.KnockHRP:
            case NoteModel.Type.KnockHLW:
            case NoteModel.Type.KnockHRW:
            case NoteModel.Type.KnockHLK:
            case NoteModel.Type.KnockHRK:
            case NoteModel.Type.ExKnockHLV:
            case NoteModel.Type.ExKnockHRV:
            case NoteModel.Type.ExKnockHLP:
            case NoteModel.Type.ExKnockHRP:
                rq = 2610;
                return true;

            case NoteModel.Type.FlickL:
            case NoteModel.Type.FlickR:
            case NoteModel.Type.ExFlickL:
            case NoteModel.Type.ExFlickR:
                rq = 2590;
                return true;

            // Mine types use vertex coloring instead of UV mapping. Group each
            // type contiguously without batching different types together.
            case NoteModel.Type.ShellNormal:
                rq = 2655;
                return true;
            case NoteModel.Type.ShellHard:
                rq = 2660;
                return true;
            case NoteModel.Type.ShellDanger:
                rq = 2665;
                return true;
            case NoteModel.Type.NeedleNormal:
                rq = 2670;
                return true;
            case NoteModel.Type.NeedleHard:
                rq = 2675;
                return true;
            case NoteModel.Type.NeedleDanger:
                rq = 2680;
                return true;
            case NoteModel.Type.RectNormal:
                rq = 2685;
                return true;
            case NoteModel.Type.RectHard:
                rq = 2690;
                return true;
            case NoteModel.Type.RectDanger:
                rq = 2695;
                return true;

            default:
                rq = 0;
                return false;
        }
    }
    // Alpha-tested note bodies keep writing depth. A small per-queue bias
    // preserves the native hold-end -> flick -> tap order for coplanar quads
    // without changing material sharing inside any existing batch.
    private static float getCoplanarDepthOffset(int renderQueue)
    {
        switch (renderQueue)
        {
            case 2590:
                return -1f;
            case 2600:
                return -2f;
            default:
                return 0f;
        }
    }

    private static bool layerKey(Renderer renderer, out int key)
    {
        var shared = renderer.sharedMaterial;
        if (shared == null)
        {
            key = 0;
            return false;
        }

        var meshFilter = renderer.GetComponent<MeshFilter>();
        var mesh = meshFilter != null ? meshFilter.sharedMesh : null;
        const int prime = 397;
        key = (shared.GetInstanceID() * prime) ^ (mesh != null ? mesh.GetInstanceID() : 0);
        return true;
    }

    private static Dictionary<int, Dictionary<int, int>> orderLayers()
    {
        var prefabs = MU3.Util.SingletonMonoBehaviour<AssetAssign>.instance.note.assigns;
        var groups = new Dictionary<int, List<List<int>>>();
        foreach (var noteModel in NotesTable.noteModelTbl)
        {
            var prefab = prefabs[(int)noteModel.assetType];
            if (prefab == null)
                continue;

            var rqBase = getOptimalRenderQueue(noteModel.type, out var rq) ? rq : noteModel.renderQueue;
            if (!groups.TryGetValue(rqBase, out var sequences))
            {
                sequences = new List<List<int>>();
                groups[rqBase] = sequences;
            }

            var sequence = new List<int>();
            foreach (var renderer in prefab.GetComponentsInChildren<Renderer>())
            {
                if (layerKey(renderer, out var key))
                    sequence.Add(key);
            }
            sequences.Add(sequence);
        }

        var offsets = new Dictionary<int, Dictionary<int, int>>();
        foreach (var group in groups)
            offsets[group.Key] = mergeLayers(group.Value);
        return offsets;
    }

    private static Dictionary<int, int> mergeLayers(List<List<int>> sequences)
    {
        var seen = new List<int>();
        var below = new Dictionary<int, HashSet<int>>();
        foreach (var sequence in sequences)
        {
            for (var i = 0; i < sequence.Count; i++)
            {
                var key = sequence[i];
                if (!below.TryGetValue(key, out var keys))
                {
                    keys = new HashSet<int>();
                    below[key] = keys;
                    seen.Add(key);
                }
                for (var j = 0; j < i; j++)
                {
                    if (sequence[j] != key)
                        keys.Add(sequence[j]);
                }
            }
        }

        var offsets = new Dictionary<int, int>();
        while (offsets.Count < seen.Count)
        {
            var next = -1;
            var fallback = -1;
            for (var i = 0; i < seen.Count && next < 0; i++)
            {
                var key = seen[i];
                if (offsets.ContainsKey(key))
                    continue;
                if (fallback < 0)
                    fallback = i;
                var ready = true;
                foreach (var lower in below[key])
                {
                    if (!offsets.ContainsKey(lower))
                    {
                        ready = false;
                        break;
                    }
                }
                if (ready)
                    next = i;
            }
            offsets[seen[next >= 0 ? next : fallback]] = offsets.Count;
        }
        return offsets;
    }

    [MonoModReplace]
    public new NotesCacheItem createNoteModel(NoteModel noteModel)
    {
        if (_instancedMaterials == null)
            _instancedMaterials = new Dictionary<int, Dictionary<int, Material>>();
        if (_layerOffsets == null)
            _layerOffsets = orderLayers();
        if (_processedItems == null)
            _processedItems = new HashSet<int>();
        if (_mirrorApplied == null)
            _mirrorApplied = new HashSet<int>();

        var notesCache = _noteCacheList[(int)noteModel.type];
        var notesCacheItem = notesCache.pop();

        var itemKey = ((int)noteModel.type << 16) | notesCacheItem.index;
        if (!_processedItems.Contains(itemKey))
        {
            _processedItems.Add(itemKey);

            var rqBase = getOptimalRenderQueue(noteModel.type, out var rq)
                ? rq
                : noteModel.renderQueue;

            if (!_instancedMaterials.TryGetValue(rqBase, out var matCache))
            {
                matCache = new Dictionary<int, Material>();
                _instancedMaterials[rqBase] = matCache;
            }
            if (!_layerOffsets.TryGetValue(rqBase, out var offsets))
            {
                offsets = new Dictionary<int, int>();
                _layerOffsets[rqBase] = offsets;
            }

            var renderers = notesCacheItem.go.GetComponentsInChildren<Renderer>();
            foreach (var renderer in renderers)
            {
                if (!layerKey(renderer, out var matMeshKey))
                    continue;

                if (!matCache.TryGetValue(matMeshKey, out var instanced))
                {
                    if (!offsets.TryGetValue(matMeshKey, out var offset))
                    {
                        offset = offsets.Count;
                        offsets[matMeshKey] = offset;
                    }
                    instanced = new Material(renderer.sharedMaterial)
                    {
                        renderQueue = rqBase + offset
                    };
                    if (instanced.HasProperty("_DepthOffset"))
                        instanced.SetFloat("_DepthOffset", getCoplanarDepthOffset(rqBase));
                    matCache[matMeshKey] = instanced;
                }

                renderer.sharedMaterial = instanced;
            }
        }

        if (noteModel.mirror && !_mirrorApplied.Contains(itemKey))
        {
            _mirrorApplied.Add(itemKey);
            var renderers = notesCacheItem.go.GetComponentsInChildren<Renderer>(true);
            foreach (var renderer in renderers)
            {
                renderer.transform.rotation = Quaternion.Euler(0f, 0f, 180f) *
                                              renderer.transform.rotation;
            }
        }

        return notesCacheItem;
    }
}
