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

        var versions = versionPaths.Select(path =>
        {
            var directory = Path.GetFullPath(path);
            var assembly = Path.Combine(directory, gameName);
            if (!File.Exists(assembly))
                throw new FileNotFoundException($"{gameName} not found in version directory {directory}");
            return new GameVersion(Path.GetFileName(directory), assembly);
        }).ToArray();

        Console.WriteLine($"{modName} against:");
        foreach (var version in versions)
        {
            using var module = ModuleDefinition.ReadModule(version.Assembly);
            Console.WriteLine($"  {version.Name}  {gameName} {module.Mvid}");
        }

        var links = new List<string>();
        var switches = new List<string>();
        var arms = 0;
        var applied = 0;
        foreach (var version in versions)
        {
            var result = SwitchCheck.Run(version.Assembly, mod, Path.Combine(workPath, version.Name));
            links.AddRange(result.Links.Select(finding => $"{version.Name}: {finding}"));
            switches.AddRange(result.Switches.Select(finding => $"{version.Name}: {finding}"));
            arms = result.Arms;
            if (result.Links.Count == 0)
                applied++;
        }
        var (bodies, replaced) = ReplacedBodies.Run(mod, versions);

        var failed = 0;
        failed += Report("links", $"applies to {applied} of {versions.Length} versions", links);
        failed += Report("switches", $"{arms} arms on {applied} of {versions.Length} versions", switches);
        failed += Report("replaced-bodies", $"{replaced} replaced methods", bodies);
        return failed == 0 ? 0 : 1;
    }

    static int Report(string rule, string scope, List<string> findings)
    {
        Console.WriteLine($"{rule,-16} {(findings.Count == 0 ? "ok  " : "FAIL")}  {scope}");
        foreach (var finding in findings)
            Console.WriteLine("  " + finding);
        return findings.Count == 0 ? 0 : 1;
    }
}

sealed record GameVersion(string Name, string Assembly);
