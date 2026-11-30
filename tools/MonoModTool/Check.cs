using Mono.Cecil;

static class Check
{
    const string ModSuffix = ".mm.dll";

    public static int Run(string modPath, string workPath, string[] versionPaths)
    {
        var mod = Path.GetFullPath(modPath);
        var modName = Path.GetFileName(mod);
        if (!modName.EndsWith(ModSuffix, StringComparison.Ordinal))
            throw new ArgumentException($"mod must be named <assembly>.<name>{ModSuffix}: {modName}");
        var stem = modName[..^ModSuffix.Length];
        var gameName = stem[..stem.LastIndexOf('.')] + ".dll";

        GameVersions table;
        using (var module = ModuleDefinition.ReadModule(mod))
            table = GameVersions.Read(module);

        var versions = versionPaths.Select(path =>
        {
            var directory = Path.GetFullPath(path);
            var assembly = Path.Combine(directory, gameName);
            if (!File.Exists(assembly))
                throw new FileNotFoundException($"{gameName} not found in version directory {directory}");
            return new GameVersion(Path.GetFileName(directory), directory, assembly);
        }).ToArray();

        Console.WriteLine($"{modName} against:");
        foreach (var version in versions)
            Console.WriteLine($"  {version.Name}  {gameName} {Mvid(version.Assembly)}");

        var builds = new List<string>();
        if (!versions.Select(version => version.Name).SequenceEqual(table.Names))
            builds.Add($"checked versions are {string.Join(", ", versions.Select(version => version.Name))}, " +
                       $"the table lists {string.Join(", ", table.Names)}");
        foreach (var version in versions)
        {
            var recorded = table.Build(version.Name);
            var actual = Mvid(Path.Combine(version.Directory, table.Assembly + ".dll"));
            if (recorded != null && recorded != actual)
                builds.Add($"{version.Name}: {table.Assembly}.dll is build {actual}, the table says {recorded}");
        }

        var links = new List<string>();
        var switches = new List<string>();
        var arms = 0;
        var applied = 0;
        foreach (var version in versions)
        {
            var result = SwitchCheck.Run(version.Assembly, mod, Path.Combine(workPath, version.Name), table, version.Name);
            links.AddRange(result.Links.Select(finding => $"{version.Name}: {finding}"));
            switches.AddRange(result.Switches.Select(finding => $"{version.Name}: {finding}"));
            arms = result.Arms;
            if (result.Links.Count == 0)
                applied++;
        }
        var (bodies, replaced) = ReplacedBodies.Run(mod, versions, table);
        var (enums, enumCount) = EnumValues.Run(mod, versions, table);

        var failed = 0;
        failed += Report("versions", $"{table.Names.Count} builds in the table", builds);
        failed += Report("links", $"applies to {applied} of {versions.Length} versions", links);
        failed += Report("switches", $"{arms} arms on {applied} of {versions.Length} versions", switches);
        failed += Report("replaced-bodies", $"{replaced} replaced methods", bodies);
        failed += Report("enums", $"{enumCount} game enums", enums);
        return failed == 0 ? 0 : 1;
    }

    static Guid Mvid(string assembly)
    {
        using var module = ModuleDefinition.ReadModule(assembly);
        return module.Mvid;
    }

    static int Report(string rule, string scope, List<string> findings)
    {
        Console.WriteLine($"{rule,-16} {(findings.Count == 0 ? "ok  " : "FAIL")}  {scope}");
        foreach (var finding in findings)
            Console.WriteLine("  " + finding);
        return findings.Count == 0 ? 0 : 1;
    }
}

sealed record GameVersion(string Name, string Directory, string Assembly);
