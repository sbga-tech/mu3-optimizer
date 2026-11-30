using System;
using System.Collections.Generic;
using Mono.Cecil;
using MonoMod.InlineRT;

namespace MonoMod;

[AttributeUsage(AttributeTargets.Field)]
class GameBuildAttribute : Attribute
{
    public GameBuildAttribute(string mvid)
    {
    }
}

[AttributeUsage(AttributeTargets.Class)]
class SinceGameVersionAttribute : Attribute
{
    public SinceGameVersionAttribute(string version)
    {
    }
}

[AttributeUsage(AttributeTargets.Class)]
class BeforeGameVersionAttribute : Attribute
{
    public BeforeGameVersionAttribute(string version)
    {
    }
}

static class GameVersion
{
    public const string Assembly = "Assembly-CSharp";

    [GameBuild("250f9bfe-c166-4b75-b38d-8f1868dad6ee")]
    public const string V150 = "1.50.00";

    [GameBuild("36349864-aaab-4bb1-85ee-5a0fe0dd63f1")]
    public const string V151 = "1.51.00";

    [GameBuild("40538f14-5de3-47ab-b04d-7282c5ced763")]
    public const string V152 = "1.52.00";

    [GameBuild("21d877ef-d4bc-4289-b86e-dbdba4a4efd2")]
    public const string V155 = "1.55.00";

    [GameBuild("68305ade-6e65-4f19-a8ff-a5c8129b74b2")]
    public const string V160 = "1.60.00";
}

static partial class MonoModRules
{
    private const string OtherGameVersion = "OtherGameVersion";
    private const string GameBuildAttributeName = "MonoMod." + nameof(GameBuildAttribute);
    private const string SinceAttributeName = "MonoMod." + nameof(SinceGameVersionAttribute);
    private const string BeforeAttributeName = "MonoMod." + nameof(BeforeGameVersionAttribute);

    private static void ApplyGameVersion(ModuleDefinition module, ModuleDefinition target)
    {
        MonoModRule.Flag.Set(OtherGameVersion, false);
        var table = module.GetType("MonoMod." + nameof(GameVersion)) ??
                    throw new InvalidOperationException("MonoMod." + nameof(GameVersion) + " not found in " + module.Name);
        var versions = new List<string>();
        var current = -1;
        foreach (var field in table.Fields)
        {
            foreach (var attribute in field.CustomAttributes)
            {
                if (attribute.AttributeType.FullName != GameBuildAttributeName)
                    continue;
                if (new Guid((string)attribute.ConstructorArguments[0].Value) == target.Mvid)
                    current = versions.Count;
                versions.Add((string)field.Constant);
            }
        }

        var conditional = 0;
        foreach (var type in module.Types)
            conditional += ApplyGameVersion(type, versions, current);
        if (conditional == 0)
            return;
        if (target.Assembly.Name.Name != GameVersion.Assembly)
            throw new InvalidOperationException("Patch types for specific game versions can only target " + GameVersion.Assembly);
        if (current < 0)
            Console.WriteLine("[Steroid] game build " + target.Mvid + " is not a known version; patches written for specific versions are off.");
    }

    private static int ApplyGameVersion(TypeDefinition type, List<string> versions, int current)
    {
        var conditional = 0;
        var applies = true;
        for (var index = type.CustomAttributes.Count - 1; index >= 0; index--)
        {
            var attribute = type.CustomAttributes[index];
            var name = attribute.AttributeType.FullName;
            if (name != SinceAttributeName && name != BeforeAttributeName)
                continue;

            var version = (string)attribute.ConstructorArguments[0].Value;
            var boundary = versions.IndexOf(version);
            if (boundary < 0)
                throw new InvalidOperationException(type.FullName + " names game version " + version + ", which MonoMod." + nameof(GameVersion) + " does not list");
            applies &= current >= 0 && (name == SinceAttributeName ? current >= boundary : current < boundary);
            type.CustomAttributes.RemoveAt(index);
            conditional = 1;
        }

        if (!applies)
        {
            var switched = false;
            foreach (var attribute in type.CustomAttributes)
            {
                if (attribute.AttributeType.FullName != "MonoMod.MonoModIfFlag")
                    continue;
                attribute.ConstructorArguments[0] = new CustomAttributeArgument(attribute.ConstructorArguments[0].Type, OtherGameVersion);
                switched = true;
            }

            if (!switched)
                throw new InvalidOperationException(type.FullName + " is for specific game versions and needs a MonoModIfFlag switch");
        }

        foreach (var nested in type.NestedTypes)
            conditional += ApplyGameVersion(nested, versions, current);
        return conditional;
    }

    private static bool IsForOtherGameVersion(TypeDefinition type)
    {
        foreach (var attribute in type.CustomAttributes)
        {
            if (attribute.AttributeType.FullName == "MonoMod.MonoModIfFlag" &&
                (string)attribute.ConstructorArguments[0].Value == OtherGameVersion)
                return true;
        }

        return false;
    }
}
