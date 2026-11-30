using System.Globalization;
using System.Text.RegularExpressions;
using Mono.Cecil;
using Mono.Cecil.Cil;
using Mono.Cecil.Rocks;

static class ReplacedBodies
{
    const string OriginalPrefix = "orig_";
    static readonly Regex CompilerGenerated = new(@"<[^<>\s]*>[\w$]+", RegexOptions.Compiled);

    public static (List<string> Findings, int Count) Run(string modPath, IReadOnlyList<GameVersion> versions, GameVersions table)
    {
        using var mod = ModuleDefinition.ReadModule(modPath);
        var games = versions.Select(version => ModuleDefinition.ReadModule(version.Assembly)).ToArray();
        try
        {
            var types = games.Select(game => TypeShapes.All(game).ToDictionary(type => type.FullName)).ToArray();
            var findings = new List<string>();
            var count = 0;
            foreach (var patch in TypeShapes.All(mod))
            {
                var attribute = patch.CustomAttributes.FirstOrDefault(item => item.AttributeType.FullName == "MonoMod.MonoModPatch");
                if (attribute == null)
                    continue;
                var target = ((string)attribute.ConstructorArguments[0].Value).Replace("global::", "").Replace('+', '/');
                var covered = Enumerable.Range(0, versions.Count)
                    .Where(index => table.Applies(patch, versions[index].Name))
                    .ToArray();
                if (covered.Length == 0)
                    continue;
                var wrapped = patch.Methods
                    .Where(method => method.Name.StartsWith(OriginalPrefix, StringComparison.Ordinal))
                    .Select(method => method.Name[OriginalPrefix.Length..])
                    .ToHashSet();

                foreach (var method in patch.Methods)
                {
                    if (!method.HasBody || method.IsConstructor || wrapped.Contains(method.Name) ||
                        method.Name.StartsWith(OriginalPrefix, StringComparison.Ordinal) ||
                        method.CustomAttributes.Any(item => item.AttributeType.FullName == "MonoMod.MonoModIgnore"))
                        continue;

                    var originals = covered
                        .Select(index => types[index].TryGetValue(target, out var type) ? Original(type, method) : null)
                        .ToArray();
                    if (originals.All(original => original == null))
                        continue;

                    count++;
                    var newest = versions[covered[^1]].Name;
                    var compiledAgainst = originals[^1] == null ? null : Text(originals[^1]!);
                    var absent = new List<string>();
                    var different = new List<string>();
                    for (var index = 0; index < originals.Length - 1; index++)
                    {
                        if (originals[index] == null)
                            absent.Add(versions[covered[index]].Name);
                        else if (Text(originals[index]!) != compiledAgainst)
                            different.Add(versions[covered[index]].Name);
                    }

                    var name = $"{target}::{method.Name} ({patch.Name})";
                    if (compiledAgainst == null)
                        findings.Add($"{name}: no original in {newest}");
                    if (absent.Count > 0)
                        findings.Add($"{name}: no original in {string.Join(", ", absent)}");
                    if (different.Count > 0)
                        findings.Add($"{name}: original differs from {newest} in {string.Join(", ", different)}");
                }
            }
            return (findings, count);
        }
        finally
        {
            foreach (var game in games)
                game.Dispose();
        }
    }

    static MethodDefinition? Original(TypeDefinition type, MethodDefinition patch)
    {
        var candidates = type.Methods
            .Where(method => method.Name == patch.Name && method.Parameters.Count == patch.Parameters.Count)
            .ToArray();
        if (candidates.Length <= 1)
            return candidates.FirstOrDefault();
        var signature = Signature(patch);
        return candidates.FirstOrDefault(method => Signature(method) == signature);
    }

    static string Signature(MethodDefinition method) =>
        string.Join(",", method.Parameters.Select(parameter => parameter.ParameterType.FullName));

    static string Text(MethodDefinition method)
    {
        var names = new Dictionary<string, string>();
        var seen = new HashSet<MethodDefinition>();
        var lines = new List<string>();
        var pending = new Queue<MethodDefinition>();
        pending.Enqueue(method);
        while (pending.Count > 0)
        {
            var current = pending.Dequeue();
            if (!seen.Add(current) || !current.HasBody)
                continue;

            string Name(string text) => CompilerGenerated.Replace(text, match =>
                names.TryGetValue(match.Value, out var known) ? known : names[match.Value] = $"<generated{names.Count}>");

            current.Body.SimplifyMacros();
            var instructions = current.Body.Instructions;
            lines.Add("BODY " + Name(current.FullName));
            foreach (var instruction in instructions)
            {
                var operand = instruction.Operand switch
                {
                    null => "",
                    Instruction to => "@" + instructions.IndexOf(to),
                    Instruction[] table => string.Join(",", table.Select(to => "@" + instructions.IndexOf(to))),
                    VariableDefinition variable => $"V{variable.Index}:{Name(variable.VariableType.FullName)}",
                    ParameterDefinition parameter => "A" + parameter.Index,
                    MemberReference member => Name(member.FullName),
                    IFormattable number => number.ToString(null, CultureInfo.InvariantCulture),
                    var other => other.ToString(),
                };
                lines.Add(instruction.OpCode.Name + " " + operand);

                foreach (var helper in Helpers(instruction.Operand))
                    pending.Enqueue(helper);
            }
        }
        return string.Join("\n", lines);
    }

    static IEnumerable<MethodDefinition> Helpers(object? operand)
    {
        var declaring = operand switch
        {
            TypeReference type => type,
            MemberReference member => member.DeclaringType,
            _ => null,
        };
        if (declaring?.GetElementType() is not TypeDefinition owner)
            return [];
        if (Generated(owner))
            return owner.Methods;
        if (operand is MethodReference method && method.Name.StartsWith('<'))
            return owner.Methods.Where(candidate => candidate.Name == method.Name);
        return [];
    }

    static bool Generated(TypeDefinition type)
    {
        for (var current = type; current != null; current = current.DeclaringType)
        {
            if (current.Name.StartsWith('<'))
                return true;
        }
        return false;
    }
}
