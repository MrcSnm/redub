/**
 * This module provides a way to build redub plugins.
 * Redub plugins are meant to be a replacement for using rdmd.
 * Since rdmd is an external program, its cache evaluation is not so good, and it doesn't have
 * real integration with the build system. A build plugin is the best way to improve it.
 */
module redub.plugin.build;
import redub.buildapi;
import core.simd;
import redub.tree_generators.dub;

version(DigitalMars)
    enum DefaultCompiler = "dmd";
else version(NMC)
    enum DefaultCompiler = "nmc";
else
    enum DefaultCompiler = "ldc2";


private immutable string apiImport = import("redub/plugin/api.d");

string getPluginImportDir()
{
    import redub.building.cache;
    import redub.misc.path;
    return buildNormalizedPath(getCacheFolder(), "plugins", "import");
}
private void writePluginImport()
{
    import redub.misc.path;
    import std.file;
    string importPath = buildNormalizedPath(getPluginImportDir(), "redub", "plugin");
    if(!exists(importPath))
        mkdirRecurse(importPath);

    string importFilePath = buildNormalizedPath(importPath, "api.d");

    if(exists(importFilePath))
    {
        static string cachedFile;
        if(cachedFile == null)
            cachedFile = readText(importFilePath);
        if(cachedFile == apiImport)
            return;
    }

    std.file.write(buildNormalizedPath(importPath, "api.d"), apiImport);
}

private enum legacyPreBuildHint =
    "preBuild was renamed to postGenerate. Rename the method keeping its signature, "
    ~"remove the old void preGenerate()/postGenerate(), and keep postBuild().";

private bool usesLegacyPreBuild(string path)
{
    import std.algorithm.searching : canFind, endsWith;
    import std.file : SpanMode, dirEntries, exists, isDir, readText;

    if(!exists(path))
        return false;
    if(!isDir(path))
        return readText(path).canFind("preBuild");
    foreach(entry; dirEntries(path, SpanMode.depth))
    {
        if(entry.isDir || !entry.name.endsWith(".d"))
            continue;
        try
        {
            if(readText(entry.name).canFind("preBuild"))
                return true;
        }
        catch(Exception) {}
    }
    return false;
}

private void warnLegacyPreBuild(string path)
{
    import redub.logging : errorTitle;
    if(usesLegacyPreBuild(path))
        errorTitle("Plugin migration: ", legacyPreBuildHint);
}

BuildConfiguration injectPluginCfg(BuildConfiguration base, string pluginName, CompilationInfo cInfo)
{
    import redub.building.cache;
    base.targetName = base.name = pluginName ~"_"~DefaultCompiler;
    base.versions~= "RedubPlugin";
    base.dFlags~= "-i";
    ///DO NOT SHARE D RUNTIME AS WE CAN'T GUARANTEE REDUB IS BEING BUILT TO SHARE IT.
    if(DefaultCompiler == "ldc2" || DefaultCompiler == "nmc")
        base.dFlags~= "-link-defaultlib-shared=false";
    base.sourcePaths~= getPluginImportDir();
    base.importDirectories~= getPluginImportDir();
    base.targetType = TargetType.dynamicLibrary;

    return base;
}

void buildPlugin(string pluginName, string inputFile, CompilationInfo cInfo)
{
    import redub.command_generators.automatic;
    import redub.command_generators.commons;
    import redub.parsers.environment;
    import redub.building.utils;
    import redub.building.cache;
    import redub.tooling.compiler_identification;
    import redub.logging;
    import std.path;
    import std.file;
    writePluginImport();


    if(exists(inputFile) && isDir(inputFile))
    {
        buildPluginProject(inputFile, cInfo);
        return;
    }

    import std.path : dirName;
    BuildConfiguration b = injectPluginCfg(BuildConfiguration.init, pluginName, cInfo);
    b.sourceFiles = [inputFile];
    b.outputDirectory = dirName(inputFile);


    CompilationInfo s = CompilationInfo(getCompiler(DefaultCompiler), null);
    import std.stdio;
    writeln("Building Plugin with compiler ", s.compiler.d.bin, " ", s.compiler.d.version_);

    string buildCmds;
    string pluginHash = hashFrom(b, s, true);
    string inDir = getCacheOutputDir(pluginHash, b, s, true);
    string cmdFile1, cmdFile2;
    string[string] env = getRedubEnv();

    auto compileResult = finishCompilerExec(b, s.compiler, inDir, b.outputDirectory, execCompiler(b, s.compiler, getCompilationFlags(b, s, pluginHash, true), buildCmds, true, cmdFile1, env));
    
    if(compileResult.status) {
        errorTitle("", compileResult.output);
        errorTitle("Plugin Flags: ", buildCmds);
        warnLegacyPreBuild(inputFile);
        throw new Exception("Plugin compilation failed for '"~pluginName~"': "~compileResult.output);
    }
    
    auto linkProcess = linkBase(const ThreadBuildData(b, ExtraInformation(isRoot: true)), s, pluginHash, buildCmds, cmdFile2);
    auto linkResult = waitProcessExec(linkProcess);
    if(linkResult.status) {
        errorTitle("", linkResult.output);
        errorTitle("Plugin Flags: ", buildCmds);
        warnLegacyPreBuild(inputFile);
        throw new Exception("Plugin link failed for '"~pluginName~"': "~linkResult.output);
    }
    ///The link output is written to the cache, so deliver it like a root build does.
    copyOutputBestEffort(inDir, b.outputDirectory);

    scope(exit)
    {
        if(cmdFile1)
            std.file.remove(cmdFile1);
        if(cmdFile2)
            std.file.remove(cmdFile2);
    }
}


void buildPluginProject(string pluginDir, CompilationInfo cInfo)
{
    import redub.api;
    import redub.logging;
    writePluginImport();

    LogLevel level = getLogLevel();
    setLogLevel(LogLevel.error);

    version(NMC)
        enum preferredCompiler = "nmc";
    else version(LDC)
        enum preferredCompiler = "ldc2";
    else
        enum preferredCompiler = "dmd";

    ProjectDetails pluginDetails = resolveDependencies(ResolveInfo.init, CompilationDetails(CompilationInfo(getCompiler(preferredCompiler), null), includeEnvironmentVariables: false), ProjectToParse(null, pluginDir));
    if(!pluginDetails.tree)
        throw new Exception("Could not build plugin at path "~pluginDir);

    pluginDetails.bCreateSelections = false;
    pluginDetails.tree.requirements.cfg = injectPluginCfg(pluginDetails.tree.requirements.cfg, pluginDetails.tree.name, cInfo);
    try
        pluginDetails = buildProject(pluginDetails);
    catch(Throwable e)
    {
        warnLegacyPreBuild(pluginDir);
        throw e;
    }
    finally
        setLogLevel(level);
}