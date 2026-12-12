module redub.buildapi;
public import std.system:OS, ISA, instructionSetArchitecture;
public import redub.tooling.compiler_identification: Compiler, CompilerBinary, Archiver, AcceptedArchiver;
public import redub.plugin.api;
import redub.logging;
import redub.package_searching.api;
import d_dependencies;
import std.traits : getUDAs;


///vX.X.X
enum RedubVersionOnly = "v1.38.7";
///Redub vX.X.X
enum RedubVersionShort = "Redub "~RedubVersionOnly;
///Redub vX.X.X - Description
enum RedubVersion = RedubVersionShort ~ " - A reimagined DUB. Built With "~__VENDOR__~" v"~getDFrontendVersion~" at "~__DATE__;

private string getDFrontendVersion()
{
    import std.conv:to;
    string ret = __VERSION__.to!string;
    return ret[0..$-3]~"."~ret[$-3..$];
}

enum OSExtension
{
    webAssembly = OS.unknown + 1,
    emscripten,
    visionOS
}

enum ISAExtension
{
    wasm64 = ISA.unknown + 1
}

///Readable name for OS values, including OSExtension values.
string osName(OS os)
{
    import std.conv : to;
    auto ext = cast(OSExtension)os;
    switch(ext)
    {
        case OSExtension.webAssembly: return "webassembly";
        case OSExtension.emscripten: return "emscripten";
        case OSExtension.visionOS: return "visionos";
        default:
            return os == OS.unknown ? "unknown" : os.to!string;
    }
}

/**
 * CompilationInfo is important for the hash calculation and thus is passed all around while building.
 * This guarantees that if any of its configuration changes, a build can be retriggered or recovered
 */
struct CompilationInfo
{
    Compiler compiler;
    private string _arch;
    OS targetOS;
    ISA isa;
    bool isSimulator;
    string macosSysroot;

    this(Compiler compiler, string arch)
    {
        import std.process;
        import std.string:chomp;
        import redub.command_generators.commons;
        this.compiler = compiler;
        this._arch = arch;
        this.targetOS = osFromArch(arch);
        this.isa = isaFromArch(arch);
        this.isSimulator = isSimulatorFromArch(arch);
        version(Apple)
        {
            import redub.command_generators.commons;
            if(targetOS.isApple)
            {
                auto result = macosSysrootCommand(targetOS, isSimulator);
                if(result.status == 0)
                    this.macosSysroot = result.output.chomp;
            }
        }
    }
    ///Recomputes the derived fields (targetOS, isa, simulator and sysroot)
    ///after the architecture was changed.
    void setArch(string newArch)
    {
        this = CompilationInfo(compiler, newArch);
    }
    string arch() const { return _arch; }
    
    string compilerStr() const {return compiler.d.getCompilerString; }
    string c_compilerStr() const {return compiler.c.getCompilerString; }
    ///Where the actual compiler is. Used for plugin building
    string binPath() const {return compiler.d.bin; }
    
    private static auto macosSysrootCommand(OS o, bool isSimulator)
    {
        import std.process;
        import std.typecons;
        switch(o)
        {
            case OS.osx: return execute(["xcrun", "--show-sdk-path"]);
            case OS.iOS: 
                if(isSimulator)
                    return execute(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"]);
                return execute(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"]);
            case OS.tvOS: 
                if(isSimulator)
                    return execute(["xcrun", "--sdk", "appletvsimulator", "--show-sdk-path"]);
                return execute(["xcrun", "--sdk", "appletvos", "--show-sdk-path"]);
            case OS.watchOS: 
                if(isSimulator)
                    return execute(["xcrun", "--sdk", "watchsimulator", "--show-sdk-path"]);
                return execute(["xcrun", "--sdk", "watchos", "--show-sdk-path"]);
            default:
                OSExtension ext = cast(OSExtension)o;
                switch(ext)
                {
                    case OSExtension.visionOS: return execute(["xcrun", "--sdk", "xros", "--show-sdk-path"]);
                    default: 
                        return Tuple!(int, "status", string, "output")(1, "Target not found");
                }
        }
    }
    AcceptedArchiver getArchiverType(const ref BuildConfiguration cfg) const
    {
        import redub.tooling.archiver_identification;
        return defaultArchiverFromCompiler(cfg.getCompiler(compiler).compiler, targetOS);
    }
}


enum BundleCategories : string
{
    audioVideo = "AudioVideo",
    development = "Development",
    education = "Education",
    game = "Game",
    graphics = "Graphics",
    network = "Network",
    office = "Office",
    science = "Science",
    settings = "Settings",
    system = "System",
    utility = "Utility",


    webBrowser = "WebBrowser",
    email = "Email",
    chat = "Chat",
    wordProcessor = "WordProcessor",
    spreadsheet = "Spreadsheet",
    presentation = "Presentation",
    emulator = "Emulator",
    strategyGame = "StrategyGame",
    actionGame = "ActionGame",
    ide = "IDE",
    textEditor = "TextEditor",
    debugger = "Debugger",
    vectorGraphics = "VectorGraphics",
    _2dGraphics = "2DGraphics",
    _3dGraphics = "3DGraphics",
    photography = "Photography",
    terminalEmulator = "TerminalEmulator",
    fileManager = "FileManager",
    monitor = "Monitor"
}

struct BundleConfiguration
{
    BundleCategories[] categories;
    bool usesTerminal = true;
    string[] permissions;
    bool opengl;

    immutable(BundleConfiguration) idup() const
    {
        return BundleConfiguration(categories.dup, usesTerminal, permissions.dup, opengl);
    }
}

enum TargetType : ubyte
{
    invalid = 0, //Bug
    none,
    autodetect,
    executable,
    library,
    staticLibrary,
    dynamicLibrary,
    sourceLibrary,
    external
}

enum BuildType : string
{
    debug_ = "debug",
    plain = "plain",
    release = "release",
    release_size = "release-size",
    release_debug = "release-debug",
    compiler_verbose = "compiler-verbose",
    codegen_verbose = "codegen-verbose",
    time_trace = "time-trace",
    mixin_check = "mixin-check",
    release_nobounds = "release-nobounds",
    unittest_ = "unittest",
    profile = "profile",
    profile_gc = "profile-gc",
    docs = "docs",
    ddox = "ddox",
    cov = "cov",
    cov_ctfe = "cov-ctfe",
    depsCheck = "_depsCheck", //Internal, used to create a deps file
    unittest_cov = "unittest-cov",
    unittest_cov_ctfe = "unittest-cov-ctfe",
    syntax = "syntax",
}

bool isStaticLibrary(TargetType t)
{
    return t == TargetType.staticLibrary || t == TargetType.library;
}

bool isAnyLibrary(TargetType t)
{
    return t == TargetType.staticLibrary || t == TargetType.library || t == TargetType.dynamicLibrary;
}

///Whether the target type produces a build artifact (executable or library).
bool hasBuildableOutput(TargetType t)
{
    return t == TargetType.executable || t.isAnyLibrary;
}

bool isLinkedSeparately(TargetType t)
{
    return t == TargetType.executable || t == TargetType.dynamicLibrary;
}

///Whether the target is built entirely by commands or plugins and has no artifact of its own.
bool isExternal(TargetType t)
{
    return t == TargetType.external;
}

///Whether the configuration declares a plugin that may generate build inputs.
bool hasPlugins(const ref BuildConfiguration cfg)
{
    return cfg.preGeneratePlugins.length || cfg.postGeneratePlugins.length;
}

TargetType targetFrom(string s)
{
    import std.exception;
    TargetType ret;
    bool found = false;
    static foreach(mem; __traits(allMembers, TargetType))
    {
        if(s == mem)
        {
            found = true;
            ret = __traits(getMember, TargetType, mem);
        }
    }
    enforce(found, "Could not find targetType with value "~s);
    return ret;
}

///cacheExclude means that the value does not enter in the recipe file cache generation formula. That is good to reuse the project's output
enum cacheExclude;
///That means the same thing from cacheExclude, except it will only be excluded for the root project.
enum excludeRoot;
///Absolutized means that the strings have their environment value parsed inside the redub.parsers.automatic.postProcessBuildRequirements
enum absolutized;

struct PluginExecution
{
    string name;
    string[] args;


    immutable(PluginExecution) idup() const
    {
        return PluginExecution(name, args.dup);
    }
}

struct LangAlias { string value; }

RedubLanguages redubLanguage(string input)
{
    import redub.api;
    switch(input)
    {
        static foreach(mem; __traits(allMembers, RedubLanguages))
        {
            case mem:
                return __traits(getMember, RedubLanguages, mem);
            
            // insert altername names.
            static foreach(altname; getUDAs!(__traits(getMember, RedubLanguages, mem), LangAlias)) {
                case altname.value:
                    return __traits(getMember, RedubLanguages, mem);
            }
        }
        default:break;
    }
    throw new BuildException("Invalid language '"~input~"' received.");
}

enum RedubLanguages : ubyte
{
    D,
    C,

    @LangAlias("C++")
    CPP
}

enum RedubCommands : ubyte
{
    preGenerate,
    postGenerate,
    preBuild,
    postBuild,
    preRun,
    postRun,
    run ///Addition on redub to let you launch your artifact when cross compiling with a target.
}

///Object builds only pay off with at least this many cores.
enum MIN_OBJECT_BUILD_CPUS = 4;

enum BuildStrategy : ubyte
{
    ///Timing based choice between the other modes.
    auto_,
    ///No cache reuse: compiles every source in a single compiler invocation
    ///and links in that same invocation.
    fullOnce,
    ///Incremental: reuses cached objects and recompiles only changed files and
    ///their dependents in a single compiler invocation, then links separately.
    incrementalOnce,
    ///Incremental and parallel: reuses cached objects and compiles affected
    ///modules one per compiler process, then links separately.
    incrementalParallel,
    ///No cache reuse and parallel: compiles every module one per process, then
    ///links separately. Does not clean cached dependencies.
    fullParallel
}

BuildStrategy parseBuildStrategy(string value)
{
    switch(value)
    {
        case "auto": return BuildStrategy.auto_;
        case "full-once": return BuildStrategy.fullOnce;
        case "incremental-once": return BuildStrategy.incrementalOnce;
        case "incremental-parallel": return BuildStrategy.incrementalParallel;
        case "full-parallel": return BuildStrategy.fullParallel;
        default: throw new Exception("Unknown build strategy '"~value~"'. Use auto, full-once, incremental-once, incremental-parallel or full-parallel.");
    }
}

enum BuildConfigurationFlags : ushort
{
    none = 0,
    ///Obsolete: whenever present, --deps= will be passed to the compiler.
    outputsDeps           = 1 << 0,
    ///Uses --oq on ldc, -op on dmd (rename+move while bug exists)
    preservePath          = 1 << 1,
    compilerVerbose       = 1 << 2,
    compilerVerboseCodeGen= 1 << 3,
    defaultSource         = 1 << 4,
    defaultStringImport   = 1 << 5,
    syntaxOnly            = 1 << 6,
    ///Compile modules separately into the object dir and link the cached objects.
    reuseObjects          = 1 << 7,
    ///The build enables D unittests.
    unittestMode          = 1 << 8,


    defaultInit = preservePath,

    mergeFlags = preservePath | compilerVerbose | compilerVerboseCodeGen | syntaxOnly | unittestMode
}



///Redub-only project options. Kept out of BuildConfiguration so every copied
///configuration does not pay for fields only the root build needs.
private __gshared string[][string] trustedNoImportMixinsByProject;

void setTrustedNoImportMixins(string workingDir, string[] mixins)
{
    trustedNoImportMixinsByProject[workingDir] = mixins;
}

string[] trustedNoImportMixinsFor(string workingDir)
{
    if(auto p = workingDir in trustedNoImportMixinsByProject)
        return *p;
    return null;
}

///Builds the import scan context for the target compiler, not the compiler
///that built redub. Keeps `version(LDC)` / `version(DigitalMars)` correct.
ImportScanContext makeImportScanContext(CompilationInfo s, BuildConfiguration cfg)
{
    ImportScanContext ctx = importScanContextFor(s.targetOS, s.isa,
        s.compiler.d.getCompilerString());
    foreach(version_; cfg.versions)
        ctx.addVersion(version_);
    foreach(version_; cfg.debugVersions)
        ctx.addDebugVersion(version_);
    ctx.debugMode = cfg.isDebug;
    ctx.unittestMode = cfg.isUnittest;
    ctx.stringImportPaths = cfg.stringImportPaths;
    foreach(name; trustedNoImportMixinsFor(cfg.workingDir))
        ctx.addTrustedNoImportMixin(name);
    return ctx;
}

struct BuildConfiguration
{
    string name;
    string[] versions;
    string[] debugVersions;
    @absolutized string[] importDirectories;
    @absolutized string[] libraryPaths;
    @absolutized string[] stringImportPaths;
    string[] libraries;
    string[] frameworks;
    string[] linkFlags;
    string[] dFlags;
    @absolutized string[] sourcePaths;
    @absolutized string[] sourceFiles;
    @absolutized string[] excludeSourceFiles;
    string[] extraDependencyFiles;
    @absolutized string[] filesToCopy;
    string[][] commands;
    ///When having those files, the build will use them instead of sourcePaths + sourceFiles
    @cacheExclude string[] changedBuildFiles;
    PluginExecution[] preGeneratePlugins;
    PluginExecution[] postGeneratePlugins;
    string workingDir;
    string arch;
    string targetName;
    @absolutized string[] targetIcon;

    @excludeRoot string outputDirectory;
    @cacheExclude string runtimeWorkingDir;
    BundleConfiguration bundleConfig;

    bool isDebug;
    @cacheExclude BuildConfigurationFlags flags = BuildConfigurationFlags.defaultInit;
    @cacheExclude bool isUsingDefaultImportPaths = true;
    RedubLanguages language = RedubLanguages.D;
    TargetType targetType;
    ///Redub-only preference. CLI overrides it.
    @cacheExclude BuildStrategy buildStrategy;
    ///False disables passive timing collection.
    @cacheExclude bool buildStats = true;
    ///Starts runCommand after a successful build (web dev server targets).
    @cacheExclude bool serveAfterBuild;

    static BuildConfiguration defaultInit(string workingDir, RedubLanguages l)
    {
        import redub.misc.path;
        import std.file;
        static immutable inferredSourceFolder = ["source", "src"];
        static immutable inferredStringImportFolder = ["views"];

        static char[4096] normalizeBuffer;
        char[] temp = normalizeBuffer;

        string initialSource;
        string initialStringImport;
        BuildConfiguration ret;

        foreach(sourceFolder; inferredSourceFolder)
        {
            if(exists(normalizePath(temp, workingDir, sourceFolder)))
            {
                initialSource = sourceFolder;
                ret.flags|= BuildConfigurationFlags.defaultSource;
                break;
            }
        }

        foreach(striFolder; inferredStringImportFolder)
        {
            if(exists(normalizePath(temp, workingDir, striFolder)))
            {
                initialStringImport = striFolder;
                ret.flags|= BuildConfigurationFlags.defaultStringImport;
                break;
            }
        }


        ret.language = l;
        if(initialSource)
            ret.sourcePaths = [initialSource];
        if(initialStringImport) ret.stringImportPaths = [initialStringImport];
        ret.targetType = TargetType.autodetect;
        ret.outputDirectory = ".";
        return ret;
    }

    RedubPluginData toRedubPluginData() const
    {
        RedubPluginData ret;
        static foreach(mem; __traits(allMembers, RedubPluginData))
            __traits(getMember, ret, mem) = __traits(getMember, this, mem).dup;
        return ret;
    }

    BuildConfiguration mergeRedubPlugin(RedubPluginData pluginData) const
    {
        BuildConfiguration ret = clone;
        static foreach(mem; __traits(allMembers, RedubPluginData))
            __traits(getMember, ret, mem) = __traits(getMember, pluginData, mem);
        return ret;
    }

    bool isUnittest() const
    {
        if((flags & BuildConfigurationFlags.unittestMode) != 0)
            return true;
        import std.algorithm.searching : canFind;
        return dFlags.canFind("-unittest") || dFlags.canFind("-funittest");
    }
    bool outputsDeps() const {return (flags & BuildConfigurationFlags.outputsDeps) != 0;}
    bool reuseObjects() const {return (flags & BuildConfigurationFlags.reuseObjects) != 0;}
    bool preservePath() const {return (flags & BuildConfigurationFlags.preservePath) != 0;}
    bool syntaxOnly() const {return (flags & BuildConfigurationFlags.syntaxOnly) != 0;}
    bool compilerVerbose() const {return (flags & BuildConfigurationFlags.compilerVerbose) != 0;}
    bool compilerVerboseCodeGen() const {return (flags & BuildConfigurationFlags.compilerVerboseCodeGen) != 0;}
    bool defaultSource() const {return (flags & BuildConfigurationFlags.defaultSource) != 0;}
    bool defaultStringImport() const {return (flags & BuildConfigurationFlags.defaultStringImport) != 0;}


    immutable(BuildConfiguration) idup() const
    {
        import std.algorithm;
        import std.array;
        BuildConfiguration ret;
        static foreach(i, value; BuildConfiguration.tupleof)
        {
            static if(is(typeof(ret.tupleof[i]) == string[]) || is(typeof(ret.tupleof[i]) == string[][]))
                ret.tupleof[i] = cast(typeof(ret.tupleof[i]))this.tupleof[i].dup;
            else static if(is(typeof(ret.tupleof[i]) == BundleConfiguration))
            {
                ret.tupleof[i] = cast(BundleConfiguration)this.tupleof[i].idup;
            }
            else static if(is(typeof(ret.tupleof[i]) == PluginExecution[]))
            {
                ret.tupleof[i] = cast(PluginExecution[])this.tupleof[i].map!((const PluginExecution p) => p.idup).array;
            }
            else
                ret.tupleof[i] = this.tupleof[i];
        }
        return cast(immutable)ret;
    }

    CompilerBinary getCompiler(const Compiler c) const
    {
        final switch(language)
        {
            case RedubLanguages.C: return c.c;
            case RedubLanguages.CPP: return c.c;
            case RedubLanguages.D: return c.d;
        }
    }

    BuildConfiguration clone() const{return cast()this;}

    /**
     * This function is mainly used to merge a default configuration + a subConfiguration.
     * It does not execute a parent<-child merging, this step is done at the ProjectNode.
     * So, almost every property should be merged with each other here.
     * Params:
     *   other = The other configuration to merge
     * Returns:
     */
    BuildConfiguration merge()(const auto ref BuildConfiguration other) const
    {
        import redub.misc.either;
        BuildConfiguration ret = clone;
        ret.runtimeWorkingDir = either(other.runtimeWorkingDir, ret.runtimeWorkingDir);
        ret.targetType = either(other.targetType, ret.targetType);
        ret.targetName = either(other.targetName, ret.targetName);
        ret.targetIcon.exclusiveMerge(other.targetIcon);
        ret.outputDirectory = either(other.outputDirectory, ret.outputDirectory);
        ret.isUsingDefaultImportPaths = ret.isUsingDefaultImportPaths && other.isUsingDefaultImportPaths;
        ret = ret.mergeCommands(other);
        ret.flags|= other.flags;
        ret = ret.mergeBundleConfiguration(other);
        ret.extraDependencyFiles.exclusiveMergePaths(other.extraDependencyFiles);
        ret.filesToCopy.exclusiveMergePaths(other.filesToCopy);
        ret.stringImportPaths.exclusiveMergePaths(other.stringImportPaths);
        ret.sourceFiles.exclusiveMerge(other.sourceFiles);
        ret.excludeSourceFiles.exclusiveMerge(other.excludeSourceFiles);
        ret.sourcePaths.exclusiveMergePaths(other.sourcePaths);
        ret.importDirectories.exclusiveMergePaths(other.importDirectories);
        ret.versions.exclusiveMerge(other.versions);
        ret.debugVersions.exclusiveMerge(other.debugVersions);
        ret.dFlags.exclusiveMerge(other.dFlags);
        ret.libraries.exclusiveMerge(other.libraries);
        ret.frameworks.exclusiveMerge(other.frameworks);
        ret.libraryPaths.exclusiveMergePaths(other.libraryPaths);
        ret.linkFlags.exclusiveMerge(other.linkFlags, null, linkerMergeKeep);
        ret.serveAfterBuild = ret.serveAfterBuild || other.serveAfterBuild;
        return ret;
    }

    /**
     * This function is mainly used to merge a dependency with its parent.
     * Params:
     *   other = The parent configuration
     * Returns:
     */
    BuildConfiguration mergeForCombine(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.extraDependencyFiles.exclusiveMergePaths(other.extraDependencyFiles);
        ret.filesToCopy.exclusiveMergePaths(other.filesToCopy);
        ret.stringImportPaths.exclusiveMergePaths(other.stringImportPaths);
        ret.sourceFiles.exclusiveMerge(other.sourceFiles);
        ret.excludeSourceFiles.exclusiveMerge(other.excludeSourceFiles);
        ret.sourcePaths.exclusiveMergePaths(other.sourcePaths);
        ret.importDirectories.exclusiveMergePaths(other.importDirectories);
        ret.versions.exclusiveMerge(other.versions);
        ret.debugVersions.exclusiveMerge(other.debugVersions);
        ret.dFlags.exclusiveMerge(other.dFlags);
        ret.libraries.exclusiveMerge(other.libraries);
        ret.frameworks.exclusiveMerge(other.frameworks);
        ret.libraryPaths.exclusiveMergePaths(other.libraryPaths);
        ret.linkFlags.exclusiveMerge(other.linkFlags, null, linkerMergeKeep);
        return ret;
    }

    
     /**
     * This function is mainly used to merge a dependency with its parent.
     * Params:
     *   other = The parent configuration
     * Returns:
     */
    BuildConfiguration mergeForTarget(const ref BuildConfiguration other, bool isRoot) const
    {
        BuildConfiguration ret = clone;
        if(isRoot)
        {
            import std.algorithm.comparison;
            if(other.commands.length)
                ret = ret.mergeCommands(other);
            ret.targetName = either(other.targetName, ret.targetName);
            ret.filesToCopy.exclusiveMergePaths(other.filesToCopy);
            ret.sourceFiles.exclusiveMerge(other.sourceFiles);
            ret.excludeSourceFiles.exclusiveMerge(other.excludeSourceFiles);
            ret.sourcePaths.exclusiveMergePaths(other.sourcePaths);
            ret.extraDependencyFiles.exclusiveMergePaths(other.extraDependencyFiles);
        }
        ret.excludeSourceFiles.exclusiveMerge(other.excludeSourceFiles);
        ///D flags/imports are not valid for C/C++ dependencies and vice versa.
        if(ret.language == other.language)
        {
            ret.stringImportPaths.exclusiveMergePaths(other.stringImportPaths);
            ret.importDirectories.exclusiveMergePaths(other.importDirectories);
            ret.dFlags.exclusiveMerge(other.dFlags);
        }
        ret.versions.exclusiveMerge(other.versions);
        ret.debugVersions.exclusiveMerge(other.debugVersions);
        ret.libraries.exclusiveMerge(other.libraries);
        ret.frameworks.exclusiveMerge(other.frameworks);
        ret.libraryPaths.exclusiveMergePaths(other.libraryPaths);
        ret.linkFlags.exclusiveMerge(other.linkFlags, null, linkerMergeKeep);
        ret.serveAfterBuild = ret.serveAfterBuild || other.serveAfterBuild;
        return ret;
    }


    BuildConfiguration mergeCommands(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.preGeneratePlugins~= cast(PluginExecution[])other.preGeneratePlugins;
        ret.postGeneratePlugins~= cast(PluginExecution[])other.postGeneratePlugins;
        if(other.commands.length > ret.commands.length)
            ret.commands.length = other.commands.length;
        foreach(i, list; other.commands)
            ret.commands[i]~= list;
        return ret;
    }
    BuildConfiguration mergeFrameworks(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.frameworks.exclusiveMerge(other.frameworks);
        return ret;
    }
    BuildConfiguration mergeLibraries(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.libraries.exclusiveMerge(other.libraries);
        return ret;
    }
    BuildConfiguration mergeLibPaths(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.libraryPaths.exclusiveMergePaths(other.libraryPaths);
        return ret;
    }
    BuildConfiguration mergeImport(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.importDirectories.exclusiveMergePaths(other.importDirectories);
        ret.excludeSourceFiles.exclusiveMerge(other.excludeSourceFiles);
        return ret;
    }
    BuildConfiguration mergeStringImport(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.stringImportPaths.exclusiveMergePaths(other.stringImportPaths);
        return ret;
    }

    BuildConfiguration mergeDFlags(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.dFlags.exclusiveMerge(other.dFlags);
        return ret;
    }
    BuildConfiguration mergeBundleConfiguration(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        string[] categories = cast(string[])ret.bundleConfig.categories;
        exclusiveMerge(categories, cast(string[])other.bundleConfig.categories);
        ret.bundleConfig.categories = cast(BundleCategories[])categories;
        if(!other.bundleConfig.usesTerminal)
            ret.bundleConfig.usesTerminal = false;
        string[] permissions = cast(string[])ret.bundleConfig.permissions;
        exclusiveMerge(permissions, cast(string[])other.bundleConfig.permissions);
        ret.bundleConfig.permissions = cast(string[])permissions;
        if(other.bundleConfig.opengl)
            ret.bundleConfig.opengl = true;
        return ret;
    }

    BuildConfiguration mergeLinkFlags(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.linkFlags.exclusiveMerge(other.linkFlags, null, linkerMergeKeep);
        return ret;
    }

    BuildConfiguration mergeFilteredDflags(const ref BuildConfiguration other) const
    {
        immutable string[] filterDflags = [
            "-betterC",
            "-mixin=",
            "-ftime-trace",
            "-ftime-trace-file=",
            "-ftime-trace-granularity=",
            "-preview="
        ];

        BuildConfiguration ret = clone;
        ret.dFlags.exclusiveMerge(other.dFlags, filterDflags);
        return ret;
    }

    BuildConfiguration mergeVersions(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.versions.exclusiveMerge(other.versions);
        return ret;
    }

    BuildConfiguration mergeDebugVersions(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.debugVersions.exclusiveMerge(other.debugVersions);
        return ret;
    }
    BuildConfiguration mergeFlags(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.flags |= other.flags & BuildConfigurationFlags.mergeFlags;
        return ret;
    }
    BuildConfiguration mergeSourceFiles(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.sourceFiles.exclusiveMerge(other.sourceFiles);
        return ret;
    }
    BuildConfiguration mergeExcludedSourceFiles(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.excludeSourceFiles.exclusiveMerge(other.excludeSourceFiles);
        return ret;
    }
    BuildConfiguration mergeSourcePaths(const ref BuildConfiguration other) const
    {
        BuildConfiguration ret = clone;
        ret.sourcePaths.exclusiveMergePaths(other.sourcePaths);
        return ret;
    }


    BuildConfiguration mergeLinkFilesFromSource(const ref BuildConfiguration other) const
    {
        import redub.command_generators.commons;
        BuildConfiguration ret = clone;
        ret.sourceFiles.exclusiveMerge(getLinkFiles(other.sourceFiles));
        return ret;
    }
    pragma(inline, true)
    {
        const(string[]) preBuildCommands() const
        {
            return commands.length > RedubCommands.preBuild ? commands[RedubCommands.preBuild] : null;
        }
        const(string[]) postBuildCommands() const
        {
            return commands.length > RedubCommands.postBuild ? commands[RedubCommands.postBuild] : null;
        }
        const(string[]) preGenerateCommands() const
        {
            return commands.length > RedubCommands.preGenerate ? commands[RedubCommands.preGenerate] : null;
        }
        const(string[]) postGenerateCommands() const
        {
            return commands.length > RedubCommands.postGenerate ? commands[RedubCommands.postGenerate] : null;
        }
        const(string[]) preRunCommands() const
        {
            return commands.length > RedubCommands.preRun ? commands[RedubCommands.preRun] : null;
        }
        const(string[]) postRunCommands() const
        {
            return commands.length > RedubCommands.postRun ? commands[RedubCommands.postRun] : null;
        }
        const(string[]) runCommand() const
        {
            return commands.length > RedubCommands.run ? commands[RedubCommands.run] : null;
        }
    }
}



private auto save(TRange)(TRange input)
{
    import std.traits:isArray;
    static if(isArray!TRange)
        return input;
    else
        return input.save;
}

/**
*   This version is actually faster than the other one
*/
ref string[] exclusiveMerge(StringRange)(return scope ref string[] a, StringRange b, scope const string[] excludeFromMerge = null, scope const string[] alwaysKeep = null)
{
    import redub.libs.adv_diff.helpers.index_of;
    import std.array;
    auto app = appender!(string[]);
    scope(exit)
    {
        a~= app.data;
    }
    outer: foreach(bV; save(b))
    {
        if(bV.length == 0) continue;
        if(indexOf(excludeFromMerge, bV) != -1)
            continue;
        if(indexOf(alwaysKeep, bV) != -1)
        {
            app ~= bV;
            continue;
        }

        foreach(aV; a)
        {
            if(aV == bV)
                continue outer;
        }
        app~= bV;
    }
    return a;
}


/**
 * Used when dealing with paths. It normalizes them for not getting the same path twice.
 * This function has been optimized for less memory allocation
 */
ref string[] exclusiveMergePaths(StringRange)(return scope ref string[] a, StringRange b)
{
    static string noTrailingSlash(string input) @nogc
    {
        if(input.length > 0 && (input[$-1] == '\\' || input[$-1] == '/')) return input[0..$-1];
        return input;
    }
    static string noInitialDot(string input) @nogc
    {
        if(input.length > 1 && input[0] == '.' && (input[1] == '/' || input[1] == '\\')) return input[2..$];
        return input;
    }
    static string fixPath(string input)
    {
        return noTrailingSlash(noInitialDot(input));
    }

    import std.array;
    auto app = appender!(string[]);
    scope(exit)
    {
        a~= app.data;
    }
    outer: foreach(bPath; save(b) )
    {
        foreach(aPath; a)
        {
            if(fixPath(bPath) == fixPath(aPath))
                continue outer;
        }
        app~= bPath;
    }
    return a;
}

ref string[] inPlaceFilter(return scope ref string[] a, bool function(string obj) shouldInclude)
{
    size_t includeLength = 0;
    foreach(str; a)
    {
        if(shouldInclude(str))
            a[includeLength++] = str;
    }
    a.length = includeLength;
    return a;
}


/**
 * This may be more useful in the future. Also may increase compilation speed
 */
enum Visibility
{
    public_,
    private_,
}
Visibility VisibilityFrom(string vis)
{
    switch(vis)
    {
        default: return Visibility.public_;
        case "private": return Visibility.private_;
        case "public":  return Visibility.public_;
    }
}

string getVisibilityString(Visibility vis)
{
    final switch(vis)
    {
        case Visibility.private_: return "private";
        case Visibility.public_: return "public";
    }
}

struct RootParseResult
{
    BuildRequirements mainRequirement;
    BuildRequirements targetRequirement;
    CompilationInfo targetCompilationInfo;
}

struct Dependency
{
    string name;
    string path;
    string version_ = "*";
    BuildRequirements.Configuration subConfiguration;
    string subPackage;
    Visibility visibility = Visibility.public_;
    ///This package info is used internally for keeping all the required versions in sync, so an additional pass for changing their versions isn't needed.
    PackageInfo* pkgInfo;
    bool isOptional;
    ///Inherits from its owner. Used as a flag to not merge global dependencies with this dependency.
    bool isTarget;

    bool isSameAs(string name, string subPackage) const
    {
        return this.name == name && this.subPackage == subPackage;
    }
    bool isSubConfigurationOnly() const
    {
        return path.length == 0 && subConfiguration.name.length != 0;
    }

    ///If the pkgInfo is an internal subpackage, there's no need to rebuild the parent name.
    string parentName() const
    {
        if(!pkgInfo)
            throw new Error("Unexpected dependency without packageInfo.");
        if(subPackage && !pkgInfo.isInternalSubPackage)
            return name[0..(cast(ptrdiff_t)name.length - cast(ptrdiff_t)subPackage.length) - 1];
        return null;
    }

    bool isSameAs(Dependency other) const{return isSameAs(other.name, other.subPackage);}
}

/**
*   The information inside this struct is not used directly on the build process,
*   but may be used in other areas. One such example is for `describe`. Which will
*   get the full path for each library.
*/
struct ExtraInformation
{
    string[] librariesFullPath;
    bool isRoot;
    bool isTarget;
    ///The source paths and files merged in from sourceLibrary dependencies, which aren't the
    ///package's own modules. `redub test` leaves them out of dub_test_root.
    string[] sourceLibrarySources;
    immutable(ExtraInformation) idup() inout
    {
        return immutable ExtraInformation(
            librariesFullPath.idup,
            isRoot,
            false,
            sourceLibrarySources.idup
        );
    }
}

struct BuildRequirements
{
    BuildConfiguration cfg;
    Dependency[] dependencies;
    string version_;

    struct Configuration
    {
        string name;
        bool isDefault = true;

        this(string name, bool isDefault)
        {
            this.name = name;
            this.isDefault = isDefault;
            if(name == null)
                isDefault = true;
        }

        bool opEquals(const Configuration other) const
        {
            if(isDefault && other.isDefault) return true;
            return name == other.name;
        }
    }

    Configuration configuration;

    ExtraInformation extra;

    /**
     * Params:
     *   c = The Compiler collection
     * Returns: Actual compiler in use for the specified configuration.
     */
    CompilerBinary getCompiler(Compiler c) const
    {
        return cfg.getCompiler(c);
    }


    string targetConfiguration() const { return configuration.name; }
    string[string] getSubConfigurations() const
    {
        string[string] ret;
        foreach(dep; dependencies)
        {
            if(dep.subConfiguration.name)
                ret[dep.name] = dep.subConfiguration.name;
        }
        return ret;
    }

    /**
    *   Put every subConfiguration which aren't default and not existing in
    *   a subConfigurations map. This is useful for subConfigurations resolution.
    */
    ref string[string] mergeSubConfigurations(ref return string[string] output) const
    {
        foreach(dep; dependencies)
        {
            if(!dep.subConfiguration.isDefault && !(dep.name in output))
                output[dep.name] = dep.subConfiguration.name;
        }
        return output;
    }

    immutable(ThreadBuildData) buildData(bool isLeaf, CompilationInfo s, const string[string] env) inout
    {
        import redub.tooling.archiver_identification;
        return immutable ThreadBuildData(
            cfg.idup,
            extra.idup,
            getArchiver(s.getArchiverType(cfg), env),
            false,
            isLeaf,
            cast(immutable)env
        );
    }

    /**
     * Configurations and dependencies are merged.
     */
    BuildRequirements merge(BuildRequirements other) const
    {
        BuildRequirements ret = cast()this;
        ret.cfg = ret.cfg.merge(other.cfg);
        if(!ret.extra.isTarget)
            ret = ret.mergeDependencies(other);
        return ret;
    }
    /**
     * Configurations and dependencies are merged.
     */
    BuildRequirements mergeForTarget(BuildRequirements other, bool isRoot) const
    {
        BuildRequirements ret = cast()this;
        ret.cfg = ret.cfg.mergeForTarget(other.cfg, isRoot);
        if(!ret.extra.isTarget)
            ret = ret.mergeDependencies(other);
        return ret;
    }

    BuildRequirements mergeDependencies(BuildRequirements other) const
    {
        import std.algorithm.searching;
        import std.exception;
        BuildRequirements ret = cast()this;

        vvlog("Merging dependencies: ", ret.name, " with ", other.name, " ", other.dependencies);
        foreach(dep; other.dependencies)
        {
            ptrdiff_t index = countUntil!((d) => d.isSameAs(dep))(ret.dependencies);
            if(index == -1) ret.dependencies~= dep;
            else
            {
                if(dep.subConfiguration != ret.dependencies[index].subConfiguration)
                    enforce(ret.dependencies[index].subConfiguration.isDefault, "Can't merge 2 non default subConfigurations. ["~dep.subConfiguration.name~"] x ["~ret.dependencies[index].subConfiguration.name~"] in dependency "~dep.name);
                ret.dependencies[index].subConfiguration = dep.subConfiguration;
            }
        }
        return ret;
    }

    string name() const {return cfg.name;}
}


/**
 * Used as a final piece of information that the Threads will use.
 * It uses build configuration and has all the extra data needed here.
 * Since the requirement needs to be immutable, it can't have any pointers (Dependency).PackageInfo
 */
struct ThreadBuildData
{
    BuildConfiguration cfg;
    ExtraInformation extra;
    Archiver archiver;

    bool isRoot;
    ///Used for letting it get high priority so redub may exit fast.
    bool isLeaf;
    const string[string] env;
}


class ProjectNode
{
    BuildRequirements requirements;
    ProjectNode[] parent;
    ProjectNode[] dependencies;
    private ProjectNode[] collapsedRef;
    private ProjectNode[] internalCollapsed;
    private bool shouldRebuild = false;
    private bool needsCopyOnly = false;
    private bool _isOptional = false;
    private string[] dirtyFiles;
    private bool dirtyTruncated = false;

    string name() const { return requirements.name; }
    string targetName() const { return requirements.cfg.targetName; }

    CompilerBinary getCompiler(const Compiler c) const
    {
        return requirements.cfg.getCompiler(c);
    }

    string getOutputName(OS targetOS, ISA isa = instructionSetArchitecture) const
    {
        return getOutputName(requirements.cfg.targetType, targetOS, isa);
    }

    string getOutputPath() const
    {
        return requirements.cfg.outputDirectory;
    }

    string getOutputName(TargetType targetType, OS targetOS, ISA isa = instructionSetArchitecture) const
    {
        import redub.command_generators.commons;
        import redub.misc.path;
        return buildNormalizedPath(
            requirements.cfg.outputDirectory,
            redub.command_generators.commons.getOutputName(targetType, requirements.cfg.targetName, targetOS, isa)
        );
    }

    this(BuildRequirements req, bool isOptional, BuildRequirements targetRequirement, bool isRoot)
    {
        if(!req.extra.isTarget && targetRequirement != BuildRequirements.init)
            req = req.mergeForTarget(targetRequirement, isRoot);
        this.requirements = req;
        this._isOptional = isOptional;
    }

    bool generatesOutput(){return !requirements.cfg.syntaxOnly; }

    bool isOptional() const { return this._isOptional; }
    void makeRequired(){this._isOptional = false;}

    ProjectNode debugFindDep(string depName)
    {
        foreach(pack; collapse)
            if(pack.name == depName)
                return pack;
        return null;
    }

    bool isRoot() const { return this.parent.length == 0; }
    bool isRoot() const shared { return this.parent.length == 0; }

    ProjectNode addDependency(ProjectNode dep)
    {
        foreach(existing; dependencies)
            if(existing is dep)
                return this;
        foreach(existing; dep.parent)
            if(existing is this)
                return this;
        dep.parent~= this;
        dependencies~= dep;
        return this;
    }

    ///Detach this node from every child and every child from this node.
    ///Used when a dependency is upgraded to another version and its subtree
    ///must be rebuilt from the new recipe.
    void removeAllDependencies()
    {
        foreach(child; dependencies)
        {
            size_t writeIndex;
            foreach(parent; child.parent)
                if(parent !is this)
                    child.parent[writeIndex++] = parent;
            child.parent.length = writeIndex;
        }
        dependencies = null;
    }

    bool isFullyParallelizable()
    {
        return true;
    }

    /**
     *
     * Returns: Values being either -1, 0 or 1
     *
     *  -1: The linker flags doesn't say anything
     *  0: Linker flags explicitly set to not use (-link-internally or other linker)
     *  1: Explicitly set to use gnu ld. (-linker=ld)
     *
     */
    int isUsingGnuLinker() const
    {
        import std.string:startsWith;
        foreach(lFlag; requirements.cfg.linkFlags)
        {
            if(lFlag.startsWith("-link"))
            {
                string temp = lFlag["-link".length..$];
                switch(temp) //-link-internally
                {
                    case "-internally": return false;
                    case "-er=ld": return true;
                    default: return false;
                }
            }
        }
        return false;
    }

    /**
     * This function will iterate recursively, from bottom to top, and it:
     * - Fixes the name if it is using subPackage name type.
     * - Adds Have_ version for the current project name.
     * - Populating parent imports using children:
     * >-  Imports paths.
     * >-  Versions.
     * >-  dflags.
     * >-  sourceFiles if they are libraries.
     * - Infer target type if it is on autodetect
     * - Add the dependency as a library if it is a library
     * - Add the dependency's libraries
     * - Outputs on extra information the expected artifact
     * - Remove source libraries from projects to build
     *
     * Also receives an argument containing the collapsed reference of its unique nodes.
     */
    void finish(OS targetOS, ISA isa)
    {
        scope bool[ProjectNode] visitedBuffer;
        scope bool[ProjectNode] linkPropagatedBuffer;
        scope ProjectNode[] privatesToMerge;
        scope ProjectNode[] dependenciesToRemove;
        privatesToMerge.reserve(128);
        dependenciesToRemove.reserve(64);

        static void mergeParentInDependencies(ProjectNode root, ref ProjectNodeDfs dfs)
        {
            dfs.reset(root);
            while(!dfs.empty)
            {
                ProjectNode node = dfs.top.node;
                dfs.pop();
                foreach(dep; node.dependencies)
                {
                    dep.requirements.cfg = dep.requirements.cfg
                        .mergeVersions(node.requirements.cfg)
                        .mergeDebugVersions(node.requirements.cfg)
                        .mergeFlags(node.requirements.cfg);
                    ///D flags are not valid for C/C++ dependencies (and vice versa).
                    if(dep.requirements.cfg.language == node.requirements.cfg.language)
                        dep.requirements.cfg = dep.requirements.cfg.mergeDFlags(node.requirements.cfg);
                }
                foreach_reverse(dep; node.dependencies)
                    dfs.push(dep);
            }
        }



        static bool hasPrivateRelationship(const ProjectNode parent, const ProjectNode child)
        {
            foreach(dep; parent.requirements.dependencies)
            {
                if(dep.visibility == Visibility.private_ && matches(dep.name, child.name))
                    return true;
            }
            return false;
        }

        /**
         * This function will transfer its dependencies if they are none or sourceLibrary. Which means they aren't "compiled", but
         * they are a container of dependencies inside their parent.
         *
         * If the dependency is none or sourceLibrary, they will be transferred.
         * Params:
         *   node = The root node
         *   removedOptionals = String container for printing later warnings
         *   removedNull = String container for printing later warnings regarding dependencies without source files
         */
        static void transferDependenciesAndClearOptional(ProjectNode root, ref string[] removedOptionals, ref string[] removedNull, ref bool[string] anySourceCache, ref ProjectNodeDfs dfs)
        {
            ///Enters in the deepest node
            import redub.command_generators.commons;
            import std.string:endsWith;
            dfs.reset(root);
            while(!dfs.empty)
            {
                auto ref frame = dfs.top;
                ProjectNode node = frame.node;
                if(frame.nextChild < node.dependencies.length)
                {
                    ProjectNode child = node.dependencies[frame.nextChild];
                    bool noSource = !hasAnySource(child.requirements.cfg, anySourceCache);
                    bool transfersDependencies =
                        child.requirements.cfg.targetType == TargetType.none ||
                        child.requirements.cfg.targetType == TargetType.sourceLibrary;
                    ///init-exec is a special case that redub will filter.
                    if(child.isOptional ||
                        child.name.endsWith("init-exec") ||
                        (noSource && !transfersDependencies
                            && !child.requirements.cfg.targetType.isExternal
                            && !child.requirements.cfg.hasPlugins))
                    {
                        if(child.isOptional && hasLogLevel(LogLevel.warn))
                            removedOptionals~= child.name;
                        else if(noSource && hasLogLevel(LogLevel.warn))
                            removedNull~= child.name;
                        child.becomeIndependent();
                        continue;
                    }
                    frame.nextChild = frame.nextChild + 1;
                    dfs.push(child);
                    continue;
                }
                ///If the node is none or sourceLibrary, transfer all of its dependencies to all of its parents
                bool shouldTransfer = (node.requirements.cfg.targetType == TargetType.none && !node.isRoot) || node.requirements.cfg.targetType == TargetType.sourceLibrary;
                if(shouldTransfer)
                {
                    for(int i = 0; i < node.parent.length; i++)
                    {
                        ProjectNode p = node.parent[i];
                        foreach(dep; node.dependencies)
                            p.addDependency(dep);
                    }
                    node.dependencies = null;

                    ///Node is only independent when == none. It can't be independent on sourceLibrary since it needs to transfer its build commands.
                    if(node.requirements.cfg.targetType == TargetType.none)
                        node.becomeIndependent();
                }
                dfs.pop();
            }
        }

        static void finishSelfRequirements(ProjectNode node, OS targetOS, ISA isa)
        {
            //Finish self requirements
            import std.path;
            import std.string:replace;
            ///Format from Have_project:subpackage to Have_project_subpackage

            string have_ver = "Have_"~node.requirements.cfg.name.replace(":", "_").replace("-", "_");

            node.requirements.cfg.targetName = node.requirements.cfg.targetName.replace(":", "_");

            ///Format from projects such as match-3 into Have_match_3
            node.requirements.cfg.versions.exclusiveMerge([have_ver]);
            if(node.requirements.cfg.targetType == TargetType.autodetect)
                node.requirements.cfg.targetType = inferTargetType(node);

            ///Transforms every dependency into Have_dependency
            BuildConfiguration toMerge;
            foreach(dep; node.dependencies)
            {
                import std.string:replace;
                toMerge.versions~= "Have_"~dep.name.replace("-", "_").replace(":","_");
            }
            node.requirements.cfg = node.requirements.cfg.mergeVersions(toMerge);

            ///Execute pkg-config for Posix
            version(Posix)
            {
                if(node.requirements.cfg.targetType.isLinkedSeparately && node.requirements.cfg.libraries.length)
                {
                    import redub.command_generators.commons: getConfigurationFromLibsWithPkgConfig;
                    string[] mod;
                    BuildConfiguration pkgCfgLib = getConfigurationFromLibsWithPkgConfig(node.requirements.cfg.libraries, mod);
                    node.requirements.cfg.libraries = pkgCfgLib.libraries;
                    node.requirements.cfg = node.requirements.cfg.mergeDFlags(pkgCfgLib).mergeLinkFlags(pkgCfgLib);
                }
            }

        }
        static void finishMerging(ProjectNode target, ProjectNode input, ref bool[ProjectNode] linkPropagated, OS targetOS, ISA isa)
        {
            import redub.misc.path;
            import redub.command_generators.commons : getOutputName, isWindows;
            vvlog("Merge ", input.name, " ---> ", target.name);
            target.requirements.cfg = target.requirements.cfg.mergeVersions(input.requirements.cfg);
            ///Do not leak import dirs/flags between C/C++ and D.
            if(target.requirements.cfg.language == input.requirements.cfg.language)
            {
                target.requirements.cfg = target.requirements.cfg.mergeImport(input.requirements.cfg);
                target.requirements.cfg = target.requirements.cfg.mergeStringImport(input.requirements.cfg);
                target.requirements.cfg = target.requirements.cfg.mergeFilteredDflags(input.requirements.cfg);
            }
            if(input !in linkPropagated)
            {
                linkPropagated[input] = true;
                target.requirements.cfg = target.requirements.cfg.mergeLinkFlags(input.requirements.cfg);
            }

            target.requirements.cfg = target.requirements.cfg.mergeLinkFilesFromSource(input.requirements.cfg);

            target.requirements.extra.librariesFullPath.exclusiveMerge(
                input.requirements.extra.librariesFullPath
            );
            final switch(input.requirements.cfg.targetType) with(TargetType)
            {
                case autodetect: throw new Exception("Node should not be autodetect at this point");
                case library, staticLibrary, dynamicLibrary:
                        BuildConfiguration other = input.requirements.cfg.clone;
                        ///Windows links DLL dependencies through their import library.
                        TargetType linkType = targetOS.isWindows && other.targetType == TargetType.dynamicLibrary
                            ? TargetType.staticLibrary : other.targetType;
                        ///Add the artifact full path to the target
                        target.requirements.extra.librariesFullPath.exclusiveMerge(
                            [buildNormalizedPath(other.outputDirectory, getOutputName(linkType, other.targetName, targetOS, isa))]
                        );
                        target.requirements.cfg = target.requirements.cfg.mergeFrameworks(other);
                        target.requirements.cfg = target.requirements.cfg.mergeLibraries(other);
                        target.requirements.cfg = target.requirements.cfg.mergeLibPaths(other);
                    break;
                case sourceLibrary:
                    target.requirements.extra.sourceLibrarySources.exclusiveMerge(
                        input.requirements.cfg.sourcePaths ~ input.requirements.cfg.sourceFiles
                    );
                    target.requirements.cfg = target.requirements.cfg.mergeFrameworks(input.requirements.cfg);
                    target.requirements.cfg = target.requirements.cfg.mergeLibraries(input.requirements.cfg);
                    target.requirements.cfg = target.requirements.cfg.mergeLibPaths(input.requirements.cfg);
                    target.requirements.cfg = target.requirements.cfg.mergeSourcePaths(input.requirements.cfg);
                    target.requirements.cfg = target.requirements.cfg.mergeSourceFiles(input.requirements.cfg);
                    target.requirements.cfg = target.requirements.cfg.mergeExcludedSourceFiles(input.requirements.cfg);
                    break;
                case external:
                    target.requirements.cfg = target.requirements.cfg.mergeFrameworks(input.requirements.cfg);
                    target.requirements.cfg = target.requirements.cfg.mergeLibraries(input.requirements.cfg);
                    target.requirements.cfg = target.requirements.cfg.mergeLibPaths(input.requirements.cfg);
                    break;
                case executable: break;
                case none: throw new Exception("TargetType: none as a root project: nothing to do");
                case invalid: throw new Exception("No targetType was found.");
            }
        }

        static void finishPublic(ProjectNode root, ref bool[ProjectNode] visited, ref bool[ProjectNode] linkPropagated, ref ProjectNode[] privatesToMerge, ref ProjectNode[] dependenciesToRemove, OS targetOS, ISA isa, ref ProjectNodeDfs dfs)
        {
            dfs.reset(root);
            while(!dfs.empty)
            {
                auto ref frame = dfs.top;
                ProjectNode node = frame.node;
                if(node in visited)
                {
                    dfs.pop();
                    continue;
                }
                ///Enters in the deepest node
                if(frame.nextChild < node.dependencies.length)
                {
                    ProjectNode dep = node.dependencies[frame.nextChild];
                    frame.nextChild = frame.nextChild + 1;
                    if(!(dep in visited))
                        dfs.push(dep);
                    continue;
                }
                ///Finish defining its self requirements so they can be transferred to its parents
                finishSelfRequirements(node, targetOS, isa);
                ///If this has a private relationship, no merge occurs with parent.
                for(int i = 0; i < node.parent.length; i++)
                {
                    ProjectNode p = node.parent[i];
                    if(!hasPrivateRelationship(p, node))
                       finishMerging(p, node, linkPropagated, targetOS, isa);
                    else
                        privatesToMerge~= [p, node];
                }
                visited[node] = true;
                if(node.requirements.cfg.targetType == TargetType.sourceLibrary || (node.requirements.cfg.targetType == TargetType.none && !node.isRoot))
                    dependenciesToRemove~= node;
                dfs.pop();
            }
        }
        static void finishPrivate(ProjectNode[] privatesToMerge, ProjectNode[] dependenciesToRemove, ref bool[ProjectNode] linkPropagated, OS targetOS, ISA isa)
        {
            for(int i = 0; i < privatesToMerge.length; i+= 2)
                finishMerging(privatesToMerge[i], privatesToMerge[i+1], linkPropagated, targetOS, isa);
            foreach(node; dependenciesToRemove)
            {
                vlog("Project ", node.name, " is a ", node.requirements.cfg.targetType == TargetType.sourceLibrary ? "sourceLibrary" : "none",". Becoming independent.");
                if(node.requirements.cfg.targetType == TargetType.none && node.parent.length != 0)
                    node.dependencies = null;
                node.becomeIndependent();
            }
        }

        import std.datetime.stopwatch;
        StopWatch sw = StopWatch(AutoStart.no);
        if(hasLogLevel(LogLevel.vverbose))
            sw.start();
        string[] removedOptionals;
        string[] removedNull;
        bool[string] anySourceCache;
        ProjectNodeDfs dfs;
        transferDependenciesAndClearOptional(this, removedOptionals, removedNull, anySourceCache, dfs);
        inLogLevel(LogLevel.vverbose, vvlog("transferDependenciesAndClearOptional finished at ", sw.peek.total!"msecs", "ms"));

        mergeParentInDependencies(this, dfs);
        inLogLevel(LogLevel.vverbose, vvlog("mergeParentInDependencies finished at ", sw.peek.total!"msecs", "ms"));

        if(removedOptionals.length)
            warn("Optional Dependencies ", removedOptionals, " not included since they weren't requested as non optional from other places.");
        if(removedNull.length)
            warn("Dependencies ", removedNull, " not included since they didn't have any source file to build.");
        finishPublic(this, visitedBuffer, linkPropagatedBuffer, privatesToMerge, dependenciesToRemove, targetOS, isa, dfs);
        inLogLevel(LogLevel.vverbose, vvlog("finishPublic finished at ", sw.peek.total!"msecs", "ms"));

        finishPrivate(privatesToMerge, dependenciesToRemove, linkPropagatedBuffer, targetOS, isa);
        inLogLevel(LogLevel.vverbose,  vvlog("finishPrivate finished at ", sw.peek.total!"msecs", "ms"));

        visitedBuffer.clear();
        linkPropagatedBuffer.clear();

        dependenciesToRemove = null;
        privatesToMerge = null;
    }

    bool isUpToDate() const { return !shouldRebuild; }
    bool isUpToDate() const shared { return !shouldRebuild; }

    bool isCopyEnough() const { return needsCopyOnly; }
    bool isCopyEnough() const shared { return needsCopyOnly; }

    bool shouldEnterCompilationThread() const
    {
        return (!isUpToDate || isCopyEnough) && requirements.cfg.targetType != TargetType.none;
    }


    void setCopyEnough(const string[] files)
    {
        if(hasLogLevel(LogLevel.verbose))
            warnTitle("Project "~ name ~ " copy files: ", files);
        needsCopyOnly = true;
    }

    void setFilesDirty(const string[] files)
    {
        import redub.logging;
        if(hasLogLevel(LogLevel.verbose))
            warnTitle("Project "~ name ~ " Dirty Files: ", files);
        this.dirtyFiles = files.dup;
    }
    const(string[]) getDirtyFiles() const { return cast(const)this.dirtyFiles; }
    void setDirtyTruncated(bool value) { dirtyTruncated = value; }
    bool isDirtyTruncated() const { return dirtyTruncated; }

    ///Invalidates self and parent caches
    void invalidateCache()
    {
        needsCopyOnly = false;
        shouldRebuild = true;
        foreach(p; parent) p.invalidateCache();
    }

    /**
     * This function basically invalidates the entire tree, forcing a rebuild
     */
    void invalidateCacheOnTree()
    {
        foreach(ProjectNode node; collapse)
        {
            node.shouldRebuild = true;
            node.needsCopyOnly = false;
        }
    }

    /**
     * Can only be independent if no dependency is found.
     */
    void becomeIndependent()
    {
        import std.exception;
        enforce(dependencies.length == 0 || this.isOptional, "Dependency "~this.name~" can't be independent when having dependencies.");

        foreach(p; parent)
            for(int i = 0; i < p.dependencies.length; i++)
            {
                if(p.dependencies[i] is this)
                {
                    p.dependencies = p.dependencies[0..i] ~ p.dependencies[i+1..$];
                    break;
                }
            }
    }

    ///Collapses the tree in a single list.
    final auto collapse()
    {
        if(collapsedRef is null)
        {
            collapsedRef = generateCollapsed();
            foreach(node; collapsedRef) node.collapsedRef = collapsedRef;
        }
        static struct CollapsedRange
        {
            private ProjectNode[] nodes;
            int index = 0;
            bool empty(){return index >= nodes.length; }
            void popFront(){index++;}
            alias popBack = popFront;
            size_t length(){return nodes.length;}
            inout(ProjectNode) front() inout {return nodes[index];}
            inout(ProjectNode) back() inout {return nodes[nodes.length - (index+1)];}
        }

        return CollapsedRange(collapsedRef);
    }

    private ProjectNode[] generateCollapsed()
    {
        ProjectNode[] collapsedList;
        scope bool[ProjectNode] visitedMap;
        static void generateCollapsedImpl(ProjectNode node, ref ProjectNode[] list, ref bool[ProjectNode] visited)
        {
            if(!(node in visited) && node.requirements.cfg.targetType != TargetType.sourceLibrary)
            {
                list~= node;
                visited[node] = true;
            }
            foreach(dep; node.dependencies)
                generateCollapsedImpl(dep, list, visited);
        }
        generateCollapsedImpl(this, collapsedList, visitedMap);
        return collapsedList;
    }

    ///Will find the deepest node in the tree which is not up to date
    ProjectNode findPriorityNode() const
    {
        ProjectNode deepestDirtyNode = cast()this;
        bool[const ProjectNode] vis;
        int maxDepth = 0;

        static void impl(ref bool[const ProjectNode] visited, const ProjectNode curr, ref ProjectNode deepest, ref int maxDepth, int depth)
        {
            visited[curr] = true;
            if(depth > maxDepth)
            {
                maxDepth = depth;
                deepest = cast()curr;
            }
            foreach(dep; curr.dependencies)
            {
                if(dep !in visited && !dep.isUpToDate)
                    impl(visited, dep, deepest, maxDepth, depth + 1);
            }
        }
        impl(vis, this, deepestDirtyNode, maxDepth, 0);
        return deepestDirtyNode;
    }

    ProjectNode[] findLeavesNodes()
    {
        ProjectNode[] leaves;
        bool[ProjectNode] visited;
        findLeavesNodesImpl(leaves, visited);
        return leaves;
    }

    private void findLeavesNodesImpl(ref ProjectNode[] leaves, ref bool[ProjectNode] visited)
    {
        foreach(dep; dependencies)
            dep.findLeavesNodesImpl(leaves, visited);
        if(dependencies.length == 0)
        {
            if(!(this in visited))
            {
                leaves~= this;
                visited[this] = true;
            }
        }
    }

    ProjectNode[] getCollapsedForSelections()
    {
        if(internalCollapsed.length) return internalCollapsed;
        return collapsedRef;
    }

    /**
     * This function will try to build the entire project in a single compilation run
     */
    void combine()
    {
        import redub.api;
        ProjectNode[] leaves;
        internalCollapsed = generateCollapsed();
        while(true)
        {
            leaves = findLeavesNodes();
            if(leaves[0] is this)
                break;
            foreach(leaf; leaves)
            {
                foreach(ref leafParent; leaf.parent)
                {
                    if(leafParent.requirements.cfg.language != leaf.requirements.cfg.language)
                        throw new RedubException("Can't combine "~leafParent.name~" with "~leaf.name~". Can only combine projects with same programming language");
                    ///Keep the old target type.
                    leafParent.requirements.cfg = leafParent.requirements.cfg.mergeForCombine(leaf.requirements.cfg);
                }
                leaf.parent[0].requirements.cfg = leaf.parent[0].requirements.cfg.mergeCommands(leaf.requirements.cfg);
                leaf.becomeIndependent();
            }
        }
        this.requirements.extra.librariesFullPath = null;
    }
}

/// Reusable explicit DFS stack. The backing array keeps its capacity between passes.
struct ProjectNodeDfsFrame
{
    ProjectNode node;
    size_t nextChild;
}

struct ProjectNodeDfs
{
    ProjectNodeDfsFrame[] frames;

    void reset(ProjectNode root)
    {
        frames.length = 0;
        push(root);
    }

    void push(ProjectNode node)
    {
        size_t index = frames.length;
        frames.length = index + 1;
        frames[index] = ProjectNodeDfsFrame(node, 0);
    }

    bool empty() const { return frames.length == 0; }
    ref ProjectNodeDfsFrame top() { return frames[$ - 1]; }
    void pop() { frames.length = frames.length - 1; }
}

void putLinkerFiles(const ProjectNode tree, out string[] dataContainer, OS os, ISA isa)
{
    import redub.command_generators.commons : append;
    import std.range;

    if(tree.requirements.cfg.targetType.isStaticLibrary)
        dataContainer~= tree.getOutputName(os, isa);

    dataContainer = dataContainer.append(tree.requirements.extra.librariesFullPath.retro);
}

void putSourceFiles(const ProjectNode tree, out string[] dataContainer)
{
    import redub.command_generators.commons;
    redub.command_generators.commons.putSourceFiles(dataContainer,
        tree.requirements.cfg.workingDir,
        tree.requirements.cfg.sourcePaths,
        tree.requirements.cfg.sourceFiles,
        tree.requirements.cfg.excludeSourceFiles,
        ".d"
    );
}


enum ProjectType
{
    D,
    C,
    CPP
}

TargetType inferTargetType(const ProjectNode node)
{
    static immutable string[] filesThatInfersExecutable = ["app.d", "main.d", "app.c", "main.c"];
    import redub.misc.path;
    import std.algorithm.searching : canFind;
    import std.file : exists, dirEntries, SpanMode, DirEntry;
    import std.path : baseName;
    if(node.parent.length == 0)
    {
        static char[4096] normalizeBuffer;
        foreach(p; node.requirements.cfg.sourcePaths)
        {
            char[] temp = normalizeBuffer;
            foreach(f; filesThatInfersExecutable)
                if(exists(normalizePath(temp, p, f)))
                    return TargetType.executable;
            ///main.d/app.d may live in a package folder (e.g. src/dfmt/main.d).
            foreach(DirEntry e; dirEntries(p, SpanMode.depth))
                if(!e.isDir && filesThatInfersExecutable.canFind(baseName(e.name)))
                    return TargetType.executable;
        }
        foreach(file; node.requirements.cfg.sourceFiles)
            if(filesThatInfersExecutable.canFind(baseName(file)))
                return TargetType.executable;
    }
    return TargetType.library;
}


pragma(inline, true)
private bool matches(string inputName, string toMatch) @nogc nothrow
{
    import std.ascii;
    if(inputName.length != toMatch.length) return false;
    foreach(i; 0..inputName.length)
    {
        ///Ignore if both is not alpha num (related to _ and :)
        if(inputName[i] != toMatch[i] && (inputName[i].isAlphaNum || toMatch[i].isAlphaNum))
            return false;
    }
    return true;
}

immutable string[] linkerMergeKeep = [
    "-l",
    "-framework",
    "-L",
    "/LIBPATH",
];