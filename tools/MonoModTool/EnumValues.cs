using Mono.Cecil;

static class EnumValues
{
    public static (List<string> Findings, int Count) Run(string modPath, IReadOnlyList<GameVersion> versions, GameVersions table)
    {
        using var mod = ModuleDefinition.ReadModule(modPath);
        var games = versions.Select(version => ModuleDefinition.ReadModule(version.Assembly)).ToArray();
        try
        {
            var types = games.Select(game => TypeShapes.All(game).ToDictionary(type => type.FullName)).ToArray();
            var findings = new List<string>();
            var count = 0;

            foreach (var mirror in TypeShapes.All(mod).Where(type => type.IsEnum && type.DeclaringType != null))
            {
                var patch = mirror.DeclaringType.CustomAttributes
                    .FirstOrDefault(attribute => attribute.AttributeType.FullName == "MonoMod.MonoModPatch");
                if (patch == null)
                    continue;
                var target = ((string)patch.ConstructorArguments[0].Value).Replace("global::", "").Replace('+', '/') + "/" + mirror.Name;
                if (!types[^1].ContainsKey(target))
                    continue;

                count++;
                var expected = Members(mirror);
                for (var index = 0; index < versions.Count; index++)
                {
                    if (!table.Applies(mirror, versions[index].Name))
                        continue;
                    var difference = types[index].TryGetValue(target, out var actual)
                        ? Difference(expected, Members(actual), requireAll: true)
                        : "the enum does not exist";
                    if (difference != null)
                        findings.Add($"{target} (copied in {mirror.DeclaringType.Name}): {versions[index].Name}: {difference}");
                }
            }

            var gameAssembly = games[^1].Assembly.Name.Name;
            foreach (var name in mod.GetTypeReferences()
                         .Where(reference => reference.Scope.Name == gameAssembly)
                         .Select(reference => reference.FullName)
                         .Distinct()
                         .Order(StringComparer.Ordinal))
            {
                if (!types[^1].TryGetValue(name, out var newest) || !newest.IsEnum)
                    continue;

                count++;
                var expected = Members(newest);
                for (var index = 0; index < versions.Count - 1; index++)
                {
                    if (!types[index].TryGetValue(name, out var actual))
                        continue;
                    var difference = Difference(expected, Members(actual), requireAll: false);
                    if (difference != null)
                        findings.Add($"{name}: {versions[index].Name}: {difference}");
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

    static Dictionary<string, long> Members(TypeDefinition type) => type.Fields
        .Where(field => field.IsStatic && field.HasConstant)
        .ToDictionary(field => field.Name, field => Convert.ToInt64(field.Constant));

    static string? Difference(Dictionary<string, long> expected, Dictionary<string, long> actual, bool requireAll)
    {
        var differing = new List<string>();
        foreach (var (name, value) in expected)
        {
            if (actual.TryGetValue(name, out var other))
            {
                if (other != value)
                    differing.Add($"{name} is {other}, not {value}");
            }
            else if (requireAll)
            {
                differing.Add($"{name} is missing");
            }
        }
        if (differing.Count == 0)
            return null;
        return differing.Count == 1 ? differing[0] : $"{differing.Count} members differ, first: {differing[0]}";
    }
}
