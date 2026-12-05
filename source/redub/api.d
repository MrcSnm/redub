module redub.api;
import redub.cli.dub;
import redub.logging;
import redub.tree_generators.dub;
import redub.command_generators.automatic;
public import redub.cli.dub: ParallelType, Inference;
public import redub.parsers.environment;
public import std.system;
public import redub.buildapi;
public import redub.tooling.compiler_identification;
public import d_dependencies;

struct ProjectDetails
{
    ProjectNode tree;
    Compiler compiler;
    CompilationDetails cDetails;
    ProjectToParse targetProject;

    ///Makes the return code 0 for when using print commands.
    bool printOnly;
    int externalErrorCode = int.min;
    bool forceRebuild;
    bool postGeneratePluginsRan;
    bool cachesInvalidated;
    bool bCreateSelections = true;
    BundleType bundle = BundleType.none;
    bool bundleGenerated = false;
    string androidApk;
    bool cleanAll;
    int cleanOlderThanDays = -1;

    bool error() const {return this == ProjectDetails.init; }
    ParallelType parallelType() const { return cDetails.parallelType; }

    bool usesExternalErrorCode() const { return this.printOnly && externalErrorCode != int.min; }

    int getReturnCode()
    {
        if(error) return 1;
        else if(usesExternalErrorCode) return externalErrorCode;
        return 0;
    }

    void getLinkerFiles(out string[] output) const
    {
        import redub.command_generators.commons;
        putLinkerFiles(tree, output, osFromArch(cDetails.arch), isaFromArch(cDetails.arch));
    }
    void getSourceFiles(out string[] output) const {putSourceFiles(tree, output);}

    string getCacheOutputDir(CompilationInfo s) const
    {
        import redub.building.cache;
        import redub.misc.path;
        string hash = hashFrom(tree.requirements, s);
        return buildNormalizedPath(getCacheFolder, hash);
    }

    /**
     * Returns whatever this project is supposed to produce (.wasm, .exe, .dll, .lib, .so, ...).
     */
    string getOutputFile()
    {
        import redub.misc.path;
        import redub.command_generators.commons;

        return tree.getOutputName(
            osFromArch(cDetails.arch), isaFromArch(cDetails.arch)
        );
    }
}

/**
 * CompilationDetails are required for making proper compilation.
 */
struct CompilationDetails
{
    CompilationInfo info;
    OS targetOS() const{return info.targetOS;}
    ISA isa() const{ return info.isa;}
    bool isSimulator() const{return info.isSimulator;}

    ///This is the only required member of this struct. Must be a path to compiler or a compiler in the global context, i.e: `dmd`
    string compilerOrPath() const { return info.compilerStr(); }
    ///Must be a path to compiler or a compiler in the global context, i.e: `gcc`
    string cCompilerOrPath() const { return info.c_compilerStr();}
    ///Arch is only being used for LDC2 compilers. If arch is used, ldc2 is automatically inferred
    string arch() const { return info.arch; }
    ///Allows the MSVC linker to do incremental linking. Unrelated to the build strategy.
    Inference linkIncremental;
    ///Obsolete: writes a compiler .deps file instead of using redub's parser.
    bool outputDeps;
    ///Whether the build should force single project
    bool combinedBuild;
    ///Whether the build should be fully parallel, simple, no or inferred
    ParallelType parallelType;
    ///CLI override for the root strategy. Empty means project config wins.
    string buildStrategyOverride;
    ///CLI opt-out for passive build timing collection.
    bool recordBuildStats = true;
    /**
     * When true, it will parse the environment and merge it into the project's configuration.
     * Details can be found in `redub.parsers.environment.parse()`.
     * This flag is currently used only for plugin building.
     */
    bool includeEnvironmentVariables = true;
}
/**
 * Project in which should be parsed.
 */
struct ProjectToParse
{
    ///Optional configuration to build
    string configuration;
    ///If working directory is null, std.file.getcwd() is used
    string workingDir;
    ///Optional subpackage to build
    string subPackage;
    ///Optional recipe to use instead of workingDir's dub.json
    string recipe;
    ///Optional single argument. Used for parsing D files
    bool isSingle;
    ///Optional single argument. Used for not running preGenerate commands
    bool isDescribeOnly;
    ///Set by `redub test`: the package's "unittest" configuration is used when none is requested, as dub test does
    bool preferUnittestConfiguration;
}

struct ArgsDetails
{
    DubArguments args;
    CompilationDetails cDetails;
    ProjectToParse proj;
    InitialDubVariables dubVars;
    string buildType;
    string target;

    ResolveInfo resolveInfo() const { return ResolveInfo.fromArgs(this); }
}

struct ResolveInfo
{
    bool force;
    BundleType bundle;
    ///Forces the configuration selected for a package in the dependency graph.
    ///The key is the package name, optionally with a sub package (e.g. "renderer:gl").
    string[string] configOverrides;

    static fromArgs(const ArgsDetails args)
    {
        import std.string : indexOf;
        string[string] configOverrides;
        foreach(sc; args.args.overrideConfigs)
        {
            auto idx = sc.indexOf('/');
            if(idx == -1)
                throw new RedubException("Expected \"<package>/<configuration>\" as argument to --override-config.");
            configOverrides[sc[0 .. idx]] = sc[idx+1 .. $];
        }
        return ResolveInfo(args.args.build.force, args.args.bundle, configOverrides);
    }
}



auto timed(T)(scope T delegate() action)
{
    import std.datetime.stopwatch;
    StopWatch sw = StopWatch(AutoStart.yes);
    static struct Value
    {
        T value;
        long msecs;
    }
    Value ret = Value(action());
    ret.msecs = sw.peek.total!"msecs";
    return ret;
}

///Full parallel only pays off when a dependency also needs compiling.
private bool onlyRootDirty(ProjectNode root)
{
    foreach(node; root.collapse)
        if(node !is root && node.shouldEnterCompilationThread)
            return false;
    return true;
}

ParallelType inferParallel(ProjectDetails d)
{
    if(d.parallelType == ParallelType.auto_)
    {
        if(d.tree.collapse.length == 1)
            return ParallelType.no;
        if(d.tree.isFullyParallelizable)
            return ParallelType.full;
        return ParallelType.leaves;
    }
    return d.parallelType;
}

///Used when redub can't handle a situation
class RedubException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable nextInChain = null)
    {
        super(msg, file, line, nextInChain);
    }
}

///Used when the user does something for the exception being thrown
class BuildException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__, Throwable nextInChain = null)
    {
        super(msg, file, line, nextInChain );
    }
}

string[] getChangedBuildFiles(ProjectNode root, CompilationInfo s)
{
    import d_dependencies;
    import redub.building.cache;
    import std.string : replace, endsWith;
    if(!root.isRoot)
        throw new RedubException("Can only exclude unchanged files from root at this moment.");

    if(root.isUpToDate)
        return null;
    const string[] dirtyFiles = root.getDirtyFiles();
    ///Too many changes (or none known) are cheaper to rebuild all at once.
    if(dirtyFiles.length == 0 || root.isDirtyTruncated())
        return null;

    BuildConfiguration cfg = root.requirements.cfg;
    ImportScanContext ctx = makeImportScanContext(s, cfg);

    SourceImportGraph graph = parseSourceImportGraph(cfg.sourcePaths, cfg.sourceFiles,
        cfg.excludeSourceFiles, ctx);
    if(graph.modules.length == 0)
        return null;

    ///Cache diffs are relative to the watched directory while module paths are
    ///absolute, so match on the path suffix.
    static bool matchesModule(string modPath, string dirty)
    {
        string normalizedPath = modPath.replace("\\", "/");
        string normalizedDirty = dirty.replace("\\", "/");
        return normalizedPath == normalizedDirty
            || normalizedPath.endsWith("/" ~ normalizedDirty);
    }

    bool[string] matchedDirty;
    bool[string] changed;
    foreach(name; graph.compileOrder)
    {
        auto mod = graph.byName[name];
        foreach(dirty; dirtyFiles)
            if(matchesModule(mod.modPath, dirty))
            {
                changed[name] = true;
                matchedDirty[dirty] = true;
                break;
            }
    }
    ///A dirty source file that no longer maps to a module was removed or
    ///renamed; rebuild everything and let the caller clean the object dir.
    foreach(dirty; dirtyFiles)
        if(dirty.endsWith(".d") && !(dirty in matchedDirty))
            return null;
    ///Changes outside the source graph (or an unknown state) need a full build.
    if(changed.length == 0)
        return null;

    bool[string] affected;
    foreach(name, _; changed)
    {
        affected[name] = true;
        foreach(dependent; graph.findDependents(name))
            affected[dependent] = true;
    }

    ///Unresolved imports may hide dependents, so the incremental set is not trustworthy.
    foreach(name, mod; graph.byName)
        if(mod.isImportRisk || mod.hasUnresolvedStringMixins)
            return null;
    if(graph.skippedFiles.length)
        return null;

    string[] buildFiles;
    foreach(name; graph.compileOrder)
        if(name in affected)
            buildFiles ~= graph.byName[name].modPath;
     if(hasLogLevel(LogLevel.verbose))
        warnTitle("Project files to rebuild: ", buildFiles);
    return buildFiles.length ? buildFiles : null;
}

ModuleParsing getModulesDependencies(ProjectDetails d)
{
    import std.file;
    import redub.command_generators.commons;
    LogLevel lvl = getLogLevel();
    scope(exit)
        setLogLevel(lvl);
    setLogLevel(LogLevel.none);
	ProjectDetails depsOnly = resolveDependencies(
		ResolveInfo.init,
        d.cDetails,
        d.targetProject,
		InitialDubVariables.init,
		BuildType.depsCheck
	);
    depsOnly = buildProject(depsOnly);
    string depsPath = getDepsFilePath(depsOnly.tree, d.cDetails.info);
    
    if(!exists(depsPath))
        return null;
    return parseDependencies(std.file.readText(depsPath));
}

private int createAndroidProject(string path, string projectName, string userName,
    string gitIgnore, string gitIgnorePath, string targetDub)
{
    import redub.logging : infos;
    import redub.misc.path : buildNormalizedPath;
    import std.file : exists, mkdirRecurse, write;
    import std.conv : text;
    import core.interpolation;

    string json = i`{
    "authors": [
        "$(userName)"
    ],
    "description": "An Android OpenGL + touch application.",
    "license": "proprietary",
    "name": "$(projectName)",
    "targetType": "dynamicLibrary",
    "targetPath": "build",
    "libs": ["EGL", "GLESv2"],
    "bundleConfiguration": {
        "opengl": true
    }
}`.text;
    string source = import("android_opengl_main.d");
    string sourceDir = buildNormalizedPath(path, "source");
    mkdirRecurse(sourceDir);
    write(buildNormalizedPath(sourceDir, "android_app.d"), source);
    import redub.extensions.android_bundle : createAndroidGlueProject;
    import redub.misc.android_install : findAndroidNdk;
    createAndroidGlueProject(path, true, findAndroidNdk());
    if(!exists(gitIgnorePath))
        write(gitIgnorePath, gitIgnore);
    write(targetDub, json);
    infos("Success", " created Android OpenGL project in ", path);
    return 0;
}

int createNewProject(string projectType, string  single, string targetDirectory, bool android = false)
{
    import redub.misc.username;
    import std.conv:text;
    import std.file;
    import std.path;
    import core.interpolation;
    string projectName;
    string userName;
    string dependencies;
    string path;
    string targetPath;
    if(!single.length)
        targetPath = "\n\t\"targetPath\": \"build\",";
    if(targetDirectory is null)
        path = getcwd;
    else if(targetDirectory.isAbsolute)
        path = targetDirectory;
    else
        path = buildNormalizedPath(getcwd, targetDirectory);
    if(!exists(path))
        mkdirRecurse(path);

    import std.string:endsWith;
    if(single.length && !single.endsWith(".d"))
        single~= ".d";
    string targetDub = buildNormalizedPath(path, "dub.json");
    string targetSingle;

    if(!single.length && exists(targetDub))
    {
        errorTitle("Folder already has a project file: ", "'", targetDub, "' already exists.");
        return 1;
    }
    else if(single.length)
    {
        targetSingle = buildNormalizedPath(path, single);
        if(exists(targetSingle))
        {
            errorTitle("Folder already has a project file: ", "'", targetSingle, "' already exists.");
            return 1;
        }
    }
    projectName = single.length ? single.stripExtension : baseName(path);
    userName = getUserName();
    int returnCode = 0;
    string gitIgnore = "*.exe\n*.pdb\n*.o\n*.obj\n*.lst\n*.lnk\n*.ilk\n.history\n.dub\ndocs.json\n__dummy.html\ndocs/\nbuild/\n/"~projectName;
    foreach(ext; [".so", ".dylib", ".dll", ".a", ".lib", "-test-*"])
        gitIgnore~= "\n" ~ projectName ~ ext;
    string appSource =
`import std.stdio;

void main()
{
    writeln("Edit source/app.d to start your project.");
}`;

    string gitIgnorePath = buildNormalizedPath(path, ".gitignore");

    if(android)
    {
        if(projectType.length || single.length)
        {
            errorTitle("Cannot combine --android with --type or --single.");
            return 1;
        }
        return createAndroidProject(path, projectName, userName, gitIgnore, gitIgnorePath, targetDub);
    }

    if(projectType.length)
    {
        import redub.package_searching.dub;
        import redub.package_searching.api;
        import std.stdio;
        PackageInfo pkg = getPackage(projectType~":init-exec", null, null, "user's "~userName~" 'redub init -t' command");
        ProjectDetails d = resolveDependencies(ResolveInfo.init, CompilationDetails.init, ProjectToParse(null, pkg.path, pkg.subPackage));
        dependencies = `
    "dependencies": {`~ "\n\t\t\t\"" ~ pkg.packageName ~ `": `;
        if(!pkg.bestVersion.isMatchAll)
            dependencies~= `"~>`~pkg.bestVersion.toString~`"`;
        else
            dependencies~= `{"path": "`~ pkg.path ~ `"}`;

        dependencies~= "\n\t\t},";

        d = buildProject(d);
        if(d.error)
            return d.getReturnCode;
        chdir(path);
        returnCode = executeProgram(d, null);
        if(returnCode)
            return returnCode;
    }
    auto jsonTemplate =
i`{
    "authors": [
        "$(userName)"
    ],$(dependencies)
    "description": "A minimal D application.",$(targetPath)
    "license": "proprietary",
    "name": "$(projectName)"
}`;
    if(!projectType.length)
    {
        if(!single.length)
        {
            std.file.mkdirRecurse(buildNormalizedPath(path, "source"));
            std.file.write(buildNormalizedPath(path, "source", "app.d"), appSource);
        }
        else
            std.file.write(targetSingle, "#!/usr/bin/env redub\n/+ dub.json:\n"~jsonTemplate.text~"+/\n"~appSource);
    }

    if(!single.length)
    {
        if(!exists(gitIgnorePath))
            std.file.write(gitIgnorePath, gitIgnore);
        std.file.write(targetDub, jsonTemplate.text);
    }

    infos("Success", " created empty project in ", path);
    if(projectType)
        info("Created project using ", projectType, ":init-exec");

    return returnCode;
}

/**
 * Records in dub.selections.json, as dub does, the version of each dependency this build
 * resolved that the file doesn't list yet. The file is the record of selections across every
 * configuration, so existing entries are kept, packages this build didn't need included, the
 * package being built is never listed, and the file is only written when something changes.
 */
void createSelectionsFile(ProjectNode tree)
{
    import redub.misc.path;
    import std.algorithm : sort;
    import std.array : appender, join;
    import std.file : exists, readText, write;
    import std.path : relativePath;
    import std.string : replace;
    import hip.data.json;

    char[512] selectionsPathCache;
    char[] temp = selectionsPathCache;
    string selectionsPath = normalizePath(temp, tree.requirements.cfg.workingDir, "dub.selections.json").idup;

    static string quoted(string s) { return "\"" ~ s.replace("\\", "\\\\").replace("\"", "\\\"") ~ "\""; }

    ///Each entry's JSON text, by package name.
    string[string] entries;
    if(exists(selectionsPath))
    {
        try
        {
            JSONValue existing = parseJSON(readText(selectionsPath), true);
            foreach(name, value; existing["versions"])
            {
                if(value.type == JSONType.string_)
                    entries[name] = quoted(value.str);
                else if(value.type == JSONType.object)
                {
                    string[] fields;
                    foreach(field, fieldValue; value)
                    {
                        if(fieldValue.type != JSONType.string_)
                            throw new Exception("entry "~name~" has a field that isn't a string");
                        fields ~= quoted(field) ~ ": " ~ quoted(fieldValue.str);
                    }
                    fields.sort();
                    entries[name] = "{" ~ join(fields, ", ") ~ "}";
                }
                else
                    throw new Exception("entry "~name~" is neither a version nor an object");
            }
        }
        catch(Exception e)
        {
            warn("dub.selections.json at ", selectionsPath, " wasn't updated, since it couldn't be read: ", e.msg);
            return;
        }
    }

    string rootName = tree.name;
    getSubPackage(rootName);
    ///An entry for the package itself, which earlier versions of redub wrote, is dropped.
    bool changed = entries.remove(rootName);
    foreach(ProjectNode node; tree.getCollapsedForSelections)
    {
        if(node is tree)
            continue;
        string pkgName = node.name;
        getSubPackage(pkgName);
        if(pkgName == rootName || pkgName in entries)
            continue;
        auto req = node.requirements;
        entries[pkgName] = req.version_.length != 0
            ? quoted(req.version_)
            : "{\"path\": " ~ quoted(relativePath(req.cfg.workingDir, tree.requirements.cfg.workingDir).replace("\\", "/")) ~ "}";
        changed = true;
    }
    if(!changed || entries.length == 0)
        return;

    auto dubSelections = appender!string;
    dubSelections ~= "{\n\t\"fileVersion\": 1,\n\t\"versions\": {";
    string[] names = entries.keys;
    names.sort();
    foreach(i, name; names)
        dubSelections ~= (i ? ",\n\t\t" : "\n\t\t") ~ quoted(name) ~ ": " ~ entries[name];
    dubSelections ~= "\n\t}\n}\n";
    write(selectionsPath, dubSelections.data);
}

bool isProjectUpToDate(ref ProjectDetails d)
{
    import redub.building.cache : AdvCacheFormula;
    import redub.building.compile : prepareBuild;
    d.cachesInvalidated = false;
    AdvCacheFormula sharedFormula;
    AdvCacheFormula preprocessed;
    if(!prepareBuild(d, sharedFormula, preprocessed))
        return false;
    return d.tree.isUpToDate;
}


private enum AUTO_MIN_MODULES = 8;
private enum AUTO_MIN_COMPILE_WEIGHT = 10_000;

private struct ResolvedBuildStrategy
{
    BuildStrategy strategy;
    bool reuseObjects;
}

private bool isPerModuleStrategy(BuildStrategy strategy)
{
    return strategy == BuildStrategy.incrementalParallel
        || strategy == BuildStrategy.fullParallel;
}

///Combined merges dependencies into the root and drops the per-package link
///metadata, so the separate object link cannot find its entry point.
private BuildStrategy guardCombinedBuildStrategy(BuildStrategy strategy, bool combinedBuild)
{
    if(!combinedBuild || !isPerModuleStrategy(strategy))
        return strategy;
    warn("Per-module build strategies are not supported with --combined; using 'full-once'.");
    return BuildStrategy.fullOnce;
}

private bool autoPrefersObjects(BuildConfiguration cfg, Compiler compiler, CompilationInfo session)
{
    CompilerBinary rootCompiler = cfg.getCompiler(compiler);
    if(!isDCompiler(rootCompiler) || cfg.syntaxOnly || !cfg.targetType.hasBuildableOutput)
        return false;
    try
    {
        ImportScanContext ctx = makeImportScanContext(session, cfg);
        string[] sourceDirs = cfg.sourceFiles.length ? null : cfg.sourcePaths;
        SourceImportGraph graph = parseSourceImportGraph(sourceDirs, cfg.sourceFiles,
            cfg.excludeSourceFiles, ctx, true);
        ///A skipped file means the graph is incomplete, so object mode cannot
        ///know what to compile.
        if(graph.skippedFiles.length)
            return false;
        size_t weight;
        bool importRisk;
        foreach(name; graph.compileOrder)
        {
            auto mod = graph.byName[name];
            importRisk = importRisk || mod.isImportRisk || mod.hasUnresolvedStringMixins;
            weight += mod.compileWeight;
        }
        vlog("auto graph: ", graph.modules.length, " modules, weight ", weight,
            ", import risk ", importRisk);
        ///Unresolved mixins may hide imports, so the object graph is not
        ///trustworthy even if the object build would rebuild everything.
        if(importRisk)
            return false;
        return graph.modules.length >= AUTO_MIN_MODULES
            && weight >= AUTO_MIN_COMPILE_WEIGHT;
    }
    catch(Exception) {}
    return false;
}

private BuildStrategy resolveAutoStrategy(BuildConfiguration cfg, Compiler compiler, CompilationInfo session)
{
    import std.parallelism : totalCPUs;
    if(totalCPUs < MIN_OBJECT_BUILD_CPUS)
    {
        vlog("Only ", totalCPUs, " cores available, using the incremental single build.");
        return BuildStrategy.incrementalOnce;
    }
    const bool useObjects = autoPrefersObjects(cfg, compiler, session);
    vlog("auto: ", useObjects ? "incremental-parallel" : "full-once",
        " (", cfg.targetType, ", weight-aware)");
    return useObjects ? BuildStrategy.incrementalParallel : BuildStrategy.fullOnce;
}

///DMD emits template instances into one object when compiling several modules
///at once, so a subset build cannot link them back.
private ResolvedBuildStrategy validateIncrementalOnce(
    BuildStrategy strategy, BuildConfiguration cfg, Compiler compiler, bool explicitIncremental)
{
    if(strategy != BuildStrategy.incrementalOnce)
        return ResolvedBuildStrategy(strategy);
    CompilerBinary rootCompiler = cfg.getCompiler(compiler);
    if(!isDCompiler(rootCompiler))
    {
        if(explicitIncremental)
            warn("Build strategy 'incremental-once' requires a D compiler, using 'full-once'.");
        return ResolvedBuildStrategy(BuildStrategy.fullOnce);
    }
    if(rootCompiler.compiler == AcceptedCompiler.dmd)
    {
        const string message = "Build strategy 'incremental-once' is unsafe with DMD for template-heavy code; using 'incremental-parallel'.";
        if(explicitIncremental) warn(message); else vlog(message);
        return ResolvedBuildStrategy(BuildStrategy.incrementalParallel);
    }
    return ResolvedBuildStrategy(BuildStrategy.incrementalOnce, true);
}

///Resolves the root build mode before the cache key is computed. auto must pick
///a concrete mode here: a one-shot fallback would otherwise update the object
///cache key without writing objects.
private ResolvedBuildStrategy resolveBuildStrategy(
    BuildConfiguration cfg, Compiler compiler, CompilationInfo session,
    string overrideStrategy, bool combinedBuild)
{
    BuildStrategy strategy = overrideStrategy.length
        ? parseBuildStrategy(overrideStrategy)
        : cfg.buildStrategy;
    if(strategy == BuildStrategy.auto_)
        strategy = resolveAutoStrategy(cfg, compiler, session);
    ResolvedBuildStrategy resolved = validateIncrementalOnce(strategy, cfg, compiler,
        overrideStrategy == "incremental" || overrideStrategy == "single");
    resolved.strategy = guardCombinedBuildStrategy(resolved.strategy, combinedBuild);
    return resolved;
}

ProjectDetails buildProject(ProjectDetails d)
{
    import redub.building.compile;
    import redub.building.cache;
    import redub.package_searching.cache;
    import redub.parsers.build_type;
    import redub.command_generators.commons;
    import redub.misc.console_control_handler;

    if(!d.tree)
        return d;

    if(d.cDetails.outputDeps)
        d.tree.requirements.cfg.flags |= BuildConfigurationFlags.outputsDeps;

    // Bundle preparation must happen before cache invalidation, so the cache
    // hash reflects the final target type/output directory and flags.
    string appImageBundleFolder;
    string androidBundleFolder;
    if(d.bundle != BundleType.none)
    {
        import redub.extensions.bundle;
        import redub.extensions.android_bundle;
        switch(d.bundle)
        {
            case BundleType.macos: 
                string folder = prepareForMacOSBundleGen(d);
                if(!d.bundleGenerated)
                    generateMacOSBundle(folder, d);
                break;
            case BundleType.linux: 
                appImageBundleFolder = prepareForAppImageBundle(d);
                break;
            case BundleType.android:
                androidBundleFolder = prepareForAndroidBundleGen(d);
                break;
            default: throw new RedubException("Unknown bug occurred.");
        }
    }
    const ResolvedBuildStrategy resolved = resolveBuildStrategy(
        d.tree.requirements.cfg, d.compiler, d.cDetails.info,
        d.cDetails.buildStrategyOverride, d.cDetails.combinedBuild);
    d.tree.requirements.cfg.buildStrategy = resolved.strategy;
    if(resolved.reuseObjects)
        d.tree.requirements.cfg.flags |= BuildConfigurationFlags.reuseObjects;

    AdvCacheFormula sharedFormula;
    AdvCacheFormula preprocessed;
    if(!prepareBuild(d, sharedFormula, preprocessed))
        throw new BuildException(null);
    ///Top-level files and output artifacts may change during the build, so only
    ///the already scanned source/import directories are reused.
    preprocessed.files = null;
    ProjectNode tree = d.tree;
    if(!d.cDetails.recordBuildStats)
        tree.requirements.cfg.buildStats = false;
    if(tree.requirements.cfg.reuseObjects && !tree.isUpToDate)
    {
        tree.requirements.cfg.changedBuildFiles = getChangedBuildFiles(tree, d.cDetails.info);
        ///A full rebuild must not link objects left by removed sources or old flags.
        if(tree.requirements.cfg.changedBuildFiles.length == 0)
        {
            import std.file : exists, rmdirRecurse;
            string objDir = getObjectDir(getCacheOutputDir(hashFrom(tree.requirements, d.cDetails.info),
                tree.requirements.cfg, d.cDetails.info, tree.isRoot));
            if(exists(objDir))
                rmdirRecurse(objDir);
        }
    }
    if((tree.requirements.cfg.buildStrategy == BuildStrategy.incrementalParallel
        || tree.requirements.cfg.buildStrategy == BuildStrategy.fullParallel)
        && !tree.requirements.cfg.targetType.hasBuildableOutput)
        warn("Parallel build strategies ignored: target has no buildable output.");
    if(d.bCreateSelections)
        createSelectionsFile(tree);
    ///TODO: Might be reactivated if that issue shows again.
    // int uses = tree.isUsingGnuLinker();
    // if(uses != -1)
    //     session.compiler.usesGnuLinker = uses ? true : false;
    startHandlingConsoleControl();

    auto result = timed(()
    {
        ParallelType parallel = inferParallel(d);
        if(d.parallelType == ParallelType.auto_ && parallel == ParallelType.full && onlyRootDirty(d.tree))
            parallel = ParallelType.no;
        switch(parallel)
        {
            case ParallelType.full:
                return buildProjectFullyParallelized(d, d.cDetails.info, &sharedFormula, &preprocessed);
            case ParallelType.leaves:
                return buildProjectParallelSimple(d, d.cDetails.info, &sharedFormula, &preprocessed);
            case ParallelType.no:
                return buildProjectSingleThread(d, d.cDetails.info, &sharedFormula, &preprocessed);
            default:
                throw new RedubException(`Unsupported parallel type in this step.`);
        }
    });
    clearCompilationInfoCache();
    clearBuildTypesCache();
    clearPackageCache();
    clearModifiedPATH();
    bool buildSucceeded = result.value;
    if(!buildSucceeded)
        throw new BuildException(null);

    if(d.bundle == BundleType.linux && !d.bundleGenerated && appImageBundleFolder.length)
    {
        import redub.extensions.bundle;
        generateAppImageBundle(appImageBundleFolder, d);
    }
    if(d.bundle == BundleType.android && !d.bundleGenerated && androidBundleFolder.length)
    {
        import redub.extensions.android_bundle;
        generateAndroidBundle(androidBundleFolder, d);
    }

    import redub.misc.file_size_format;
    import std.path;
    infos("Finished: ", d.tree.name, " - ", result.msecs, "ms - Rebuild up-to-date targets with --force");

    if(d.tree.requirements.cfg.targetType.hasBuildableOutput && d.tree.generatesOutput)
    {
        string generatedBin = d.getOutputFile();
        string binShortName = relativePath(generatedBin);
        binShortName = binShortName.length < generatedBin.length ? binShortName : generatedBin;
        infos("Generated ",binShortName,"(",getFileSizeFormatted(generatedBin),")");
    }

    return d;
}

ProjectDetails[] buildProjectUniversal(ArgsDetails args)
{
    version(OSX)
    {
        import std.array;
        import std.system;
        import std.process;
        import std.file;
        auto archs = ["arm64-apple-darwin", "x86_64-apple-darwin"].staticArray;
        ProjectDetails[] ret;
        ArgsDetails other = args;

        string[] lipoRun = ["lipo", "-create"];
        string oldTargetName;
        bool bundleGenerated = false;

        foreach(arch; archs)
        {
            other.cDetails.info.setArch(arch);
            ProjectDetails d = resolveDependencies(args.resolveInfo(), other.cDetails, other.proj, other.dubVars, other.buildType);
            d.bundleGenerated = bundleGenerated;

            if(!oldTargetName)
                oldTargetName = d.tree.requirements.cfg.targetName;
            d.tree.requirements.cfg.targetName~= "-"~arch;
            d = buildProject(d);
            if(d.bundleGenerated)
                bundleGenerated = true;
            ret~= d;
            lipoRun~= d.getOutputFile();
        }

        ///Keep the executable name equal to CFBundleExecutable (the app name).
        ret[0].tree.requirements.cfg.targetName = oldTargetName;
        lipoRun~= ["-output", ret[0].getOutputFile()];

        vvlog(lipoRun);
        auto res = execute(lipoRun, getRedubEnv);
        if(res.status)
            throw new BuildException(res.output);

        foreach(d; ret)
        {
            vvlog("Removing ", d.getOutputFile);
            std.file.remove(d.getOutputFile());
        }
        return ret;
    }
    else
    {
        ProjectDetails d = resolveDependencies(args.resolveInfo(), args.cDetails, args.proj, args.dubVars, args.buildType);
        return [buildProject(d)];
    }
}



bool cleanProject(ProjectDetails d, bool showMessages, bool cleanAll = false, int olderThanDays = 0)
{
    import std.file;
    import std.path;
    import redub.misc.path;
    import redub.command_generators.commons;

    static void removeFile(string filePath, bool show,  string message = null)
    {
        if(std.file.exists(filePath))
        {
            if(show)
            {
                if(message)
                    vlog(message);
                else
                    vlog("Removing ", filePath);
            }
            if(std.file.isFile(filePath))
                std.file.remove(filePath);
            else
                std.file.rmdirRecurse(filePath);
        }
    }

    auto res = timed(()
    {
        import std.typecons;
        if(showMessages)
            info("Cleaning project ", d.tree.name);
        import redub.building.cache;
        foreach(ProjectNode node; d.tree.collapse)
        {
            import redub.misc.path;

            foreach(type; [tuple("", node.requirements.cfg.targetType), tuple("-test-library", TargetType.executable)])
            {
                string output = node.getOutputName(type[1], os);
                {
                    string ext = extension(output);
                    string base = baseName(output, ext);
                    output = redub.misc.path.buildNormalizedPath(dirName(output), base~type[0]~ext);
                }
                foreach(ext; ["", getObjectExtension(os)])
                {
                    if(ext.length)
                        output = output.setExtension(ext);
                    removeFile(output, showMessages);
                }

                version(Windows)
                {
                    if(type[1].isLinkedSeparately)
                    {
                        foreach(ext; [".ilk", ".pdb"])
                        {
                            removeFile(output.setExtension(ext), showMessages);
                        }
                    }
                }
            }
            removeFile(redub.misc.path.buildNormalizedPath(node.requirements.cfg.workingDir, ".ldc2_cache"), showMessages, "Removing ldc2 cache");
            ///Compiler caches live next to the redub cache, one directory per
            ///configuration. Also check the full-once key: the strategy is only
            ///resolved when the project is built, and it changes the root hash.
            foreach(strategy; [BuildStrategy.fullOnce, BuildStrategy.auto_])
            {
                auto cfg = node.requirements.cfg;
                cfg.buildStrategy = strategy;
                string reqHash = hashFrom(cfg, d.cDetails.info, node.isRoot);
                foreach(cacheRoot; ["ldc_cache", "nmc_cache"])
                    removeFile(redub.misc.path.buildNormalizedPath(getCacheFolder(), cacheRoot, reqHash),
                        showMessages, "Removing "~cacheRoot);
            }
            foreach(copiedFile; node.requirements.cfg.filesToCopy)
            {
                string outFile = redub.misc.path.buildNormalizedPath(d.tree.requirements.cfg.outputDirectory, isAbsolute(copiedFile) ? baseName(copiedFile) : copiedFile);
                removeFile(outFile, showMessages);
            }
        }


        foreach(strategy; [BuildStrategy.fullOnce, BuildStrategy.auto_])
        {
            auto cfg = d.tree.requirements.cfg;
            cfg.buildStrategy = strategy;
            string rootHash = hashFrom(cfg, d.cDetails.info, d.tree.isRoot);
            string cacheOutput = redub.misc.path.buildNormalizedPath(getCacheFolder(), rootHash);
            string cacheFile = getCacheFilePath(rootHash);
            removeFile(cacheOutput, showMessages, "Removing cache output dir "~cacheOutput);
            removeFile(cacheFile, showMessages, "Removing cache reference file " ~ cacheFile);
        }

        if(cleanAll)
        {
            if(showMessages)
                info("Cleaning all cached build results");
            removeFile(getCacheFolder, showMessages, "Removing cache folder " ~ getCacheFolder);
            clearCompilationInfoCache();
            return true;
        }

        if(showMessages)
        {
            import std.datetime : Clock;
            import core.time : days;
            import std.string : endsWith;

            string folder = getCacheFolder;
            if(std.file.exists(folder))
            {
                ///Atomic writes leave temp files next to their target, which can
                ///now be in nested cache directories such as icons/.
                foreach(DirEntry e; std.file.dirEntries(folder, SpanMode.depth))
                    if(!e.isDir && baseName(e.name).endsWith(".tmp"))
                        removeFile(e.name, showMessages, "Removing orphan temp cache " ~ e.name);

                if(olderThanDays > 0)
                {
                    auto cutoff = Clock.currTime - days(olderThanDays);
                    foreach(DirEntry e; std.file.dirEntries(folder, SpanMode.shallow))
                    {
                        string fileName = baseName(e.name);
                        if(fileName.endsWith(".bin") && e.timeLastModified < cutoff)
                        {
                            string key = fileName[0 .. $ - 4];
                            string cacheDir = redub.misc.path.buildNormalizedPath(folder, key);
                            removeFile(e.name, showMessages, "Removing old cache reference file " ~ e.name);
                            removeFile(cacheDir, showMessages, "Removing old cache output dir " ~ cacheDir);
                        }
                    }
                }
            }
        }

        clearCompilationInfoCache();
        return true;
    });

    if(showMessages)
        info("Finished cleaning project in ", res.msecs, "ms");
    return res.value;
}

ArgsDetails resolveArguments(string[] args, bool isDescribeOnly = false)
{
    import core.stdc.stdlib;
    import redub.misc.either;
    import std.getopt;
    import std.file;

    DubArguments bArgs;
    GetoptResult res = betterGetopt(args, bArgs);
    if(res.helpWanted)
    {
        import std.getopt;
        defaultGetoptPrinter(RedubVersionShort~" build information: \n\t"~baseHelpInfo, res.options);
        exit(0);
    }

    if(bArgs.version_)
    {
        import std.stdio;
        writeln(RedubVersion);
        exit(0);
    }

    string workingDir = std.file.getcwd();
    string targetPackage = getPackageFromCli(args);
    string packageVersion = getVersionFromPackage(targetPackage);
    string subPackage = getSubPackage(targetPackage);
    string recipe;


    
    import redub.command_generators.commons;
    setSpanModeAsBreadth(bArgs.build.breadth);
    updateVerbosity(bArgs.cArgs);

    DubCommonArguments cArgs = bArgs.cArgs;
    if(cArgs.root)
        workingDir = cArgs.getRoot(workingDir);
    if(targetPackage.length && (cArgs.recipe || cArgs.root))
        throw new Error(`Can't specify a target package to build if you specify either --root or --recipe`);
    if(bArgs.single && cArgs.recipe)
        throw new RedubException("Can't set both --single and --recipe");
    if(cArgs.recipe)
        recipe = cArgs.getRecipe(workingDir);

    if(bArgs.single)
    {
        import std.path;
        if(!isAbsolute(bArgs.single))
            recipe = buildNormalizedPath(workingDir, bArgs.single);
        else
            recipe = bArgs.single;
    }
    else if(shouldFetchPackage(getLocalPackageName(workingDir, recipe), targetPackage, subPackage))
    {
        import redub.package_searching.cache;
        import redub.package_searching.entry;
        PackageInfo* info = findPackage(targetPackage, null, packageVersion, "redub-run");
        if(!info)
            throw new RedubException("Could not find the package "~targetPackage~" with version "~packageVersion);
        workingDir = info.path;
        recipe = findEntryProjectFile(info.path);
    }


    if(bArgs.arch && !bArgs.compiler) bArgs.compiler = "ldc2";

    if(bArgs.prefetch)
    {
        import redub.misc.path;
        import redub.package_searching.dub;
        string selections = redub.misc.path.buildNormalizedPath(workingDir, "dub.selections.json");
        auto timing = timed((){prefetchPackages(selections); return true;});

        foreach(pkg; fetchedPackages)
        {
            infos("Fetch Success: ", pkg.name, " v",pkg.version_, " required by ", pkg.reqBy);
        }
        fetchedPackages.length = 0;
        infos("Prefetch Finished: ", timing.msecs,"ms");
    }


    string bt = either(bArgs.buildType, BuildType.debug_);
    return ArgsDetails(
        bArgs,
        CompilationDetails(CompilationInfo(getCompiler(bArgs.compiler, bArgs.cCompiler , bArgs.compilerAssumption), bArgs.arch), bArgs.build.linkIncremental, bArgs.build.outputDeps, bArgs.build.combined, bArgs.build.parallel, bArgs.build.buildStrategy, !bArgs.build.noBuildStats),
        ProjectToParse(bArgs.config, workingDir, subPackage, recipe, bArgs.single.length != 0, isDescribeOnly),
        getInitialDubVariablesFromArguments(bArgs, DubBuildArguments.init, os, args),
        bt, bArgs.target
    );
}


/**
 * Use this function to get a project information.
 * Params:
 *   invalidateCache = Should invalidate cache or should auto check
 *   os = Target operating system
 *   cDetails = CompilationDetails, receives, the compiler to be inferred, architecture and assumptions
 *   proj = Detailed information in which project to parse. Most of the time, workingDir is the most important part.
 *   dubVars = InitialDubVariables to setup on the project
 * Returns: Completely resolved project, with all its necessary flags and paths, but still, the directory will be iterated during compilation to search for source files.
 */
ProjectDetails resolveDependencies(
    ResolveInfo resolveInfo,
    CompilationDetails cDetails = CompilationDetails.init,
    ProjectToParse proj = ProjectToParse.init,
    InitialDubVariables dubVars = InitialDubVariables.init,
    string buildType = BuildType.debug_,
    string target = null
)
{
    import std.datetime.stopwatch;
    import redub.building.cache;
    import redub.misc.either;
    import redub.command_generators.commons;
    static import redub.parsers.single;
    static import redub.parsers.automatic;
    static import redub.parsers.environment;
    static import redub.parsers.build_type;

    StopWatch st = StopWatch(AutoStart.yes);
    Compiler compiler = cDetails.info.compiler;

    with(dubVars)
    {
        import std.conv:to;
        DUB = either(DUB, "redub");
        DUB_EXE = DUB;
        DUB_CONFIG = either(DUB_CONFIG, proj.configuration);
        DUB_BUILD_TYPE = buildType;

        DUB_COMBINED = redub.parsers.environment.str(cDetails.combinedBuild);
        DC = either(DC, compiler.d.bin);
        DC_BASE = either(DC_BASE, compiler.d.bin);
        DUB_ARCH = either(DUB_ARCH, cDetails.arch, isaFromArch(cDetails.arch).to!string);
        DUB_PLATFORM = either(DUB_PLATFORM, redub.parsers.environment.str(cDetails.targetOS));
        DUB_FORCE = either(DUB_FORCE, redub.parsers.environment.str(resolveInfo.force));
    }
    redub.parsers.environment.setupBuildEnvironmentVariables(dubVars);
    if(proj.workingDir == null)
    {
        import std.file;
        proj.workingDir = std.file.getcwd;
    }
    RootParseResult res;
    {
        if(proj.isSingle)
            res = redub.parsers.single.parseProject(
                proj.workingDir,
                cDetails.info,
                BuildRequirements.Configuration(proj.configuration, false),
                proj.subPackage,
                proj.recipe,
                target,
                preferUnittestConfiguration: proj.preferUnittestConfiguration
            );
        else
            res = redub.parsers.automatic.parseProject(
                proj.workingDir,
                cDetails.info,
                BuildRequirements.Configuration(proj.configuration, false),
                proj.subPackage,
                proj.recipe,
                target,
                proj.isDescribeOnly,
                preferUnittestConfiguration: proj.preferUnittestConfiguration
            );
    }
    
    ///Change the compiler to use the possibly new cInfo.compiler
    compiler = res.targetCompilationInfo.compiler;
    cDetails.info = res.targetCompilationInfo;

    import redub.misc.wasi_sdk_install : setupWasiSdkEnvironment;
    setupWasiSdkEnvironment(cDetails.arch);
    import redub.misc.emscripten_install : setupEmscriptenEnvironment;
    setupEmscriptenEnvironment(cDetails.arch);
    import redub.misc.android_install : setupAndroidEnvironment;
    setupAndroidEnvironment(cDetails.arch);

    CompilerBinary cBin = res.mainRequirement.cfg.getCompiler(compiler);
    import redub.misc.wasi_sdk_install : checkLdcWasiAddon;
    checkLdcWasiAddon(cDetails.arch, cBin.bin);
    import redub.misc.emscripten_install : checkLdcEmscriptenAddon;
    checkLdcEmscriptenAddon(cDetails.arch, cBin.bin);
    import redub.misc.ldc_install : checkLdcAndroidAddon;
    checkLdcAndroidAddon(cDetails.arch, cBin.bin);
    if(cDetails.includeEnvironmentVariables)
        res.mainRequirement.cfg = res.mainRequirement.cfg.merge(redub.parsers.environment.parse());

    res.mainRequirement.cfg = res.mainRequirement.cfg.merge(redub.parsers.build_type.parse(buildType, cBin));

    if(resolveInfo.bundle == BundleType.android && res.targetCompilationInfo.targetOS == OS.android)
    {
        import redub.extensions.android_bundle : createAndroidGlueProject;
        import redub.misc.android_install : findAndroidNdk;
        import redub.misc.path : buildNormalizedPath;

        string ndk = findAndroidNdk();
        string glueDir = buildNormalizedPath(proj.workingDir, "android", "glue");
        bool alreadyAdded;
        foreach(dep; res.mainRequirement.dependencies)
            if(dep.name == "redub_android_glue")
            {
                alreadyAdded = true;
                break;
            }
        if(ndk.length && !alreadyAdded)
        {
            createAndroidGlueProject(proj.workingDir, res.mainRequirement.cfg.bundleConfig.opengl, ndk);
            import redub.parsers.environment : setEnvVariable;
            setEnvVariable("DUB_ARCH", res.mainRequirement.cfg.arch);
            import redub.package_searching.cache : findPackage;
            Dependency glue;
            glue.name = "redub_android_glue";
            glue.path = glueDir;
            glue.version_ = null;
            glue.pkgInfo = findPackage("redub_android_glue", null, null, res.mainRequirement.name, glueDir);
            res.mainRequirement.dependencies ~= glue;
        }
    }

    ProjectNode tree = getProjectTree(res, resolveInfo.configOverrides);

    if(cDetails.combinedBuild)
        tree.combine();

    compiler.linkIncremental = isLinkIncremental(cDetails.linkIncremental, tree);
    redub.parsers.environment.setupEnvironmentVariablesForPackageTree(tree);
    ///That now only happens at the last stage since some environment variables only finished the definition at that stage
    foreach(ProjectNode n; tree.collapse)
        n.requirements.cfg = redub.parsers.environment.parseEnvironment(n.requirements.cfg); //Second pass on environment, important since now we have all projects available in the env

    import redub.libs.colorize;
    import redub.package_searching.dub;
    import std.conv:to;
    ProjectDetails ret = ProjectDetails(tree, compiler, cDetails, proj, false, 0, resolveInfo.force);
    ret.bundle = resolveInfo.bundle;

    foreach(pkg; fetchedPackages)
    {
        infos("Fetch Success: ", pkg.name, " v",pkg.version_, " required by ", pkg.reqBy);
    }


    infos(
        "Resolved:", " - ", (st.peek.total!"msecs"), " ms \"",
        color(buildType, fg.magenta),"\" using ", cBin.bin," v", cBin.version_,
        color(" ["~ osName(res.targetCompilationInfo.targetOS) ~ "-"~res.targetCompilationInfo.isa.to!string~ "]", fg.light_cyan),
        " - ", color(inferParallel(ret).to!string~" parallel", fg.light_green)
    );
    return ret;
}

/**
 *
 * Params:
 *   projectWorkingDir = The project working dir to get the recipe
 *   recipe = The actual recipe. May be null for finding in the folder
 * Returns: The found package name. Returns null when not found
 */
string getLocalPackageName(string projectWorkingDir, string recipe = null)
{
    import redub.parsers.automatic;
    try
    {
        return getPackageName(projectWorkingDir, recipe);
    }
    catch(Exception e){}
    return null;
}

/**
 * If the target package has the same name as local, do not fetch
 * If the target package is empty, but the target sub package is not, assume local
 * Params:
 *   localPackageName = The local package name
 *   targetPackage = The target package to build
 *   targetSubPackage = The target subpackage to build
 * Returns: Whether the target package should be fetched
 */
bool shouldFetchPackage(string localPackageName, string targetPackage, string targetSubPackage)
{
    return targetPackage.length && targetPackage != localPackageName;
}


/**
 *
 * Params:
 *   linkIncremental = If auto, it will disable MSVC incremental linking when having more than 3 compilation units
 *   tree = The tree to find compilation units
 * Returns:
 */
bool isLinkIncremental(Inference linkIncremental, ProjectNode tree)
{
    final switch(linkIncremental)
    {
        case Inference.auto_: return tree.collapse.length < 3;
        case Inference.on: return true;
        case Inference.off: return false;
    }
}

string getDubWorkspacePath()
{
    import std.process;
    import std.path :isAbsolute;
    import redub.parsers.environment;
    import redub.misc.path;

    static string dubWorkspace;
    if(dubWorkspace.length)
        return dubWorkspace;

    version(Windows)
    {
        string home = "LOCALAPPDATA";
        enum dubFolder = "dub";
    }
    else
    {
        string home = "HOME";
        enum dubFolder = ".dub";
    }

    string dPath = getEnvVariable("DPATH");

    string customHome;
    if(dPath)
    {
        customHome = getEnvVariable("DUB_HOME");
        if(customHome.length && isAbsolute(customHome))
            throw new RedubException("DUB_HOME must not be an absolute path '"~customHome~"' when DPATH is defined ["~dPath~"]");
        if(!customHome)
            home = buildNormalizedPath(dPath, "dub");
        else
            home = buildNormalizedPath(dPath, customHome);
    }
    else
    {
        customHome = getEnvVariable("DUB_HOME");
        if(customHome.length)
            home = customHome;
        else
            home = getEnvVariable(home);
    }
    return dubWorkspace = buildNormalizedPath(home, dubFolder);
}


int executeProgram(ProjectDetails details, string[] args)
{
    import std.stdio;
    import redub.parsers.environment;
    import std.path;
    import std.array:join;
    import std.process;
    import redub.command_generators.commons;
    import redub.building.compile;
    int ret;

    ProjectNode tree = details.tree;
    if(tree.requirements.cfg.arch.length)
        setEnvVariable("REDUB_TARGET_ARCH", tree.requirements.cfg.arch);
    foreach(string cmd; tree.requirements.cfg.preRunCommands)
    {
        if(hasLogLevel(LogLevel.verbose))
            vlog("Executing: ", executeShell("echo "~cmd, getRedubEnv, Config.none, size_t.max, tree.requirements.cfg.workingDir).output, " at dir ", tree.requirements.cfg.workingDir);
        ret = wait(spawnShell(cmd));
        if(ret != 0)
            return ret;
    }

    if(tree.requirements.cfg.runCommand.length)
    {
        string artifact = details.bundle == BundleType.android && details.androidApk.length
            ? details.androidApk
            : getOutputPath(tree.requirements.cfg,
                details.cDetails.targetOS, details.cDetails.isa);
        setEnvVariable("BUILD_ARTIFACT", artifact);
        import std.file : thisExePath;
        import std.algorithm.iteration : map;
        import std.array : array;
        import std.string : replace;
        string[] runCommand = tree.requirements.cfg.runCommand
            .map!(s => s.replace("${REDUB}", escapeShellCommand(thisExePath)))
            .array;
        string[] cmds = arrParseEnv(runCommand);

        string targetRunCommand = join(cmds, " ") ~ " " ~join(args, " ");

        ret = wait(spawnShell(
            targetRunCommand, stdin, stdout,
            stderr, getRedubEnv, Config.none, tree.requirements.cfg.runtimeWorkingDir
            )
        );
    }
    else
    {
        ret = wait(spawnShell(
            escapeShellCommand(getOutputPath(tree.requirements.cfg,
                details.cDetails.targetOS, details.cDetails.isa)) ~ " "~ join(args, " "), stdin, stdout,
            stderr, getRedubEnv, Config.none, tree.requirements.cfg.runtimeWorkingDir
            )
        );
    }
    if(ret != 0)
        return ret;
    foreach(string cmd; tree.requirements.cfg.postRunCommands)
    {
        if(hasLogLevel(LogLevel.verbose))
            vlog("Executing: ", executeShell("echo "~cmd, getRedubEnv, Config.none, size_t.max, tree.requirements.cfg.workingDir).output, " at dir ", tree.requirements.cfg.workingDir);
        ret = wait(spawnShell(cmd));
        if(ret != 0)
            return ret;
    }
    return ret;
}


void updateVerbosity(DubCommonArguments a)
{
    import redub.logging;
    if(a.vquiet) return setLogLevel(LogLevel.none);
    if(a.verror) return setLogLevel(LogLevel.error);
    if(a.quiet) return setLogLevel(LogLevel.warn);
    if(a.verbose) return setLogLevel(LogLevel.verbose);
    if(a.vverbose) return setLogLevel(LogLevel.vverbose);
    return setLogLevel(LogLevel.info);
}
private string getPackageFromCli(ref string[] args)
{
    if (args.length < 2)
        return null;
    string ret = args[1];
    args = args[0] ~ args[2 .. $];
    return ret;
}

string getVersionFromPackage(ref string pkg)
{
    import std.algorithm.searching;
    ptrdiff_t ver = countUntil!((a => a == '@'))(pkg);
    if(ver == -1) return null;
    string ret = pkg[ver+1..$]; //Advance @ from the tag
    if(ret.length && ret[0] == 'v')
        ret = ret[1..$];
    pkg = pkg[0..ver];
    return ret;
}

string getSubPackage(ref string pkg)
{
    import std.algorithm.searching;
    ptrdiff_t subPackIndex = countUntil!((a => a == ':'))(pkg);
    if(subPackIndex == -1) return null;
    string ret = pkg[subPackIndex+1..$];
    pkg = pkg[0..subPackIndex];
    return ret;
}

immutable baseHelpInfo =
`
USAGE: redub [--version] [<command>] [<options...>] [-- [<application arguments...>]]

Manages the redub project in the current directory. If the command is omitted,
redub will default to "run". When running an application, "--" can be used to
separate redub options from options passed to the application.

Command dispatch: only the commands listed below are accepted as the first word.
Any other first word is currently run as a package name, with a deprecation
warning ("use: redub run <package>"). This will be an error in redub 2.0.
Enable the error now with --strict or REDUB_STRICT=1.

Run "redub help <command>" or "redub <command> --help" to get help for a specific command.

Available commands
==================

  Package creation
  ----------------
  init [<directory> [<dependency>...]]
                        Initializes an empty package skeleton

  Plugins
  -------
  plugins               Lists the built-in plugins available through redub:<name>

  Build, test and run
  -------------------
  run [<package>[@<version-spec>]]
                        Builds and runs a package (default command)
  build [<package>[@<version-spec>]]
                        Builds a package (uses the main package in the current
                        working directory by default)
  test [<package>[@<version-spec>]]
                        Executes the tests of the selected package
  describe [<package>[@<version-spec>]]
                        Prints a description of the specified --data files
  imports [--source=DIR...]
                        Scans the project's D sources and prints the import graph.
                        --edges prints MODULE/EDGE lines; --stats prints one TSV
                        summary line.
  clean [<package>]     Removes intermediate build files and cached build
                        results. --all also removes shared dependency caches;
                        --older-than N removes cache entries older than N days
                        (default 30).

Additions to redub commands --

setup
    Usage: redub setup [--uninstall]
    Description: Sets up redub environment variables (REDUB_PATH, REDUB_LDC_PATH, REDUB_LDC, REDUB_DMD_PATH, REDUB_DMD).
        Use --uninstall to remove them.
deps
    Usage: redub deps [<package>[@<version-spec>]]
    Description: Prints the dependency tree of the package.
configure
    Usage: redub configure [options]
    Description: Changes redub settings (for example --update-check).
help
    Usage: redub help [<command>]
    Description: Prints this help, or the help for <command>.

update
    Usage: redub update
    Description: Updates with 'git pull' redub if the current redub is a git repository. If it is not, it will download the newest git tag from redub
        repository. After updating the source, it will also optimally rebuild redub and replace the current one with the new build.
build-universal
    Usage: redub build-universal
    Description:
        Builds a package in non OSX (uses the main package in the  current working directory by default)
        On OSX, generates a single binary using arm64 and x86_64 architectures
watch
    Usage: redub watch
    Description:
        Starts watching the folders which dub.json references. If anything changes, it builds its dependents.
        You may also specify --run if you wish to run the program every time you have one change.
serve
    Usage: redub serve [<artifact|dir>] [--port=8080] [--host=127.0.0.1] [--no-open]
    Description:
        Serves a build directory for testing wasm/web builds. Generates a minimal index.html and redub.js loader when index.html is absent.
        The default browser is opened automatically unless --no-open is given.
install
    Usage: redub install <target> [<version>|help] [options]
    Description:
        Installs compilers and SDKs into the redub workspace.
        Targets: ldc, dmd, opend, wasi-sdk, emsdk, android-ndk, android-sdk.
        Run 'redub install --help' for versions, addons and examples.

use
    Usage: redub use <dmd|ldc|opend|reset> <version?|help>
    Description:
        Installs if not found and sets the specified compiler as the default one. If 'reset' is specified, the default behavior of trying to find from the
        the PATH environment is is returned.
`;

string getHelpInfo()
{
    import std.getopt;
    import std.array;
    string[2] fakeArgs;
    string[] args = fakeArgs;
    DubArguments dub;
    GetoptResult res = betterGetopt(args, dub);
    Appender!string ret;
    defaultGetoptFormatter(&ret, RedubVersionShort~" build information: \n\t"~baseHelpInfo, res.options);
    return ret.data;
}