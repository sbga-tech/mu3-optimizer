using Mono.Cecil;

sealed class GameVersions
{
    const string TableType = "MonoMod.GameVersion";
    const string BuildAttribute = "MonoMod.GameBuildAttribute";
    const string SinceAttribute = "MonoMod.SinceGameVersionAttribute";
    const string BeforeAttribute = "MonoMod.BeforeGameVersionAttribute";

    readonly string[] names;
    readonly Guid[] builds;

    GameVersions(string assembly, string[] names, Guid[] builds)
    {
        Assembly = assembly;
        this.names = names;
        this.builds = builds;
    }

    public string Assembly { get; }

    public IReadOnlyList<string> Names => names;

    public static GameVersions Read(ModuleDefinition mod)
    {
        var table = TypeShapes.Find(mod, TableType)
            ?? throw new InvalidOperationException($"{TableType} not found in {mod.Name}");
        var assembly = table.Fields.FirstOrDefault(field => field.Name == "Assembly")?.Constant as string
            ?? throw new InvalidOperationException($"{TableType}.Assembly is not a string constant");

        var names = new List<string>();
        var builds = new List<Guid>();
        foreach (var field in table.Fields)
        {
            var build = field.CustomAttributes.FirstOrDefault(attribute => attribute.AttributeType.FullName == BuildAttribute);
            if (build == null)
                continue;
            names.Add((string)field.Constant);
            builds.Add(Guid.Parse((string)build.ConstructorArguments[0].Value));
        }
        return new GameVersions(assembly, names.ToArray(), builds.ToArray());
    }

    public Guid? Build(string version)
    {
        var index = Array.IndexOf(names, version);
        return index < 0 ? null : builds[index];
    }

    public static bool IsConditional(TypeDefinition type) => Conditions(type).Any();

    public bool Applies(TypeDefinition type, string version)
    {
        var current = Array.IndexOf(names, version);
        foreach (var (since, boundaryName) in Conditions(type))
        {
            var boundary = Array.IndexOf(names, boundaryName);
            if (boundary < 0)
                throw new InvalidOperationException($"{type.FullName} names game version {boundaryName}, which {TableType} does not list");
            if (current < 0 || (since ? current < boundary : current >= boundary))
                return false;
        }
        return true;
    }

    static IEnumerable<(bool Since, string Version)> Conditions(TypeDefinition type)
    {
        for (var current = type; current != null; current = current.DeclaringType)
        {
            foreach (var attribute in current.CustomAttributes)
            {
                var name = attribute.AttributeType.FullName;
                if (name is SinceAttribute or BeforeAttribute)
                    yield return (name == SinceAttribute, (string)attribute.ConstructorArguments[0].Value);
            }
        }
    }
}
