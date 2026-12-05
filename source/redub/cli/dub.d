module redub.cli.dub;

/// The URL to the official package registry and it's default fallback registries.
static immutable string[] defaultRegistryURLs = [
	"https://code.dlang.org/",
	"https://codemirror.dlang.org/",
	"https://dub.bytecraft.nl/",
	"https://code-mirror.dlang.io/",
];



enum SkipRegistry
{
    none,
    standard,
    configured,
    all
}

enum ParallelType
{
    auto_ = "auto",
    full = "full",
    leaves = "leaves",
    no = "no"
}

enum Inference
{
    auto_ = "auto",
    off = "off",
    on = "on"
}

enum Color
{
    auto_ = "auto",
    always = "always",
    never = "never"
}

enum BundleType
{
    none,
    macos,
    linux,
    android
}

struct DubCommonArguments
{
    @("Path to operate in instead of the current working dir")
    string root;

    @("Loads a custom recipe path instead of dub.json/dub.sdl")
    string recipe;

    @(
        "Search the given registry URL first when resolving dependencies. Can be specified multiple times. Available registry types:" ~
        "  DUB: URL to DUB registry (default)" ~
        "  Maven: URL to Maven repository + group id containing dub packages as artifacts. E.g. mvn+http://localhost:8040/maven/libs-release/dubpackages"
    )
    string registry;

    @("Sets a mode for skipping the search on certain package registry types:" ~
        "  none: Search all configured or default registries (default)" ~
        "  standard: Don't search the main registry (e.g. "~defaultRegistryURLs[0]~")" ~
        "  configured: Skip all default and user configured registries"~
        "  all: Only search registries specified with --registry"
    )
    @("skip-registry")
    SkipRegistry skipRegistry;

    @("Do not perform any action, just print what would be done")
    bool annotate;

    @("Read only packages contained in the current directory")
    bool bare;

    @("Print diagnostic output")
    @("v|verbose")
    bool verbose;
    @("Print debug output")
    bool vverbose;

    @("Only print warnings and errors")
    @("q|quiet")
    bool quiet;
    @("Only print errors")
    bool verror;
    @("Print no messages")
    bool vquiet;

    @("Configure colored output. Accepted values:"~
        "       auto: Colored output on console/terminal,"~
        "             unless NO_COLOR is set and non-empty (default)"~
        "     always: Force colors enabled"~
        "      never: Force colors disabled"
    )
    Color color;

    @("Puts any fetched packages in the specified location [local|system|user].")
    string cache;

    string getRoot(string workingDir) const
    {
        import std.path;
        if(isAbsolute(root)) return root;
        return buildNormalizedPath(workingDir, root);
    }

    string getRecipe(string workingDir) const
    {
        import std.path;
        if(isAbsolute(recipe))  return recipe;
        return buildNormalizedPath(getRoot(workingDir), recipe);
    }
}

struct DubDescribeArguments
{
    @(
        "The accepted values for --data=VALUE are:

main-source-file, dflags, lflags, libs, linker-files, source-files, versions,
debug-versions, import-paths, string-import-paths, import-files, options
"
    )
    string[] data;
}

struct DubArguments
{
    DubCommonArguments cArgs;
    DubBuildArguments build;
    
    @("Specifies the type of build to perform. Note that setting the DFLAGS environment variable will override the build type with custom flags." ~
    "Possible names:")
    @("build|b")
    string buildType;

    @("Builds the specified configuration. Configurations can be defined in dub.json")
    @("config|c")
    string config;

    @("Overrides the configuration selected for a package in the dependency graph. Format: <package>[:<subpackage>]/<configuration>. Can be used multiple times.")
    @("override-config")
    string[] overrideConfigs;

    @("Removes all cached build results, including shared dependency and compiler caches")
    @("all")
    bool cleanAll;

    @("Removes cache entries older than the given number of days")
    @("older-than")
    int cleanOlderThan = -1;

    @(
        "Specifies the compiler binary to use (can be a path)\n" ~
        "dmd, ldc (For the C Compilers, use -cc or --cCompiler) gcc, g++ \n"~
        "The compiler version can also be specified, e.g: ldc2@1.42.0 or even use SemVer - ldc2@>=1.42"
    )
    @("dc|compiler")
    string compiler;

    @(
        "Specifies which C compiler binary to use "~
        "The current supported C compilers are [gcc, g++, clang, cl]"
    )
    @("cc|c-compiler")
    string cCompiler;


    @("Specifies where the target output is.")
    @("targetPath|dest")
    string targetPath;

    @("Specifies the target name")
    string targetName;

    @(
        "Specifies a version string which contains the compiler name and its version "~
        "This can make the dependency resolution a lot faster since executing compiler --version won't be necessary "~
        "Valid format: \"dmd v[2.106.0]\", \"ldc2 v[1.36.0] f[2.105.0]\" - v stands for compiler version, f for frontend"
    )
    @("assume-compiler")
    string compilerAssumption;

    @("Force a different architecture (e.g. x86 or x86_64)")
    @("a|arch")
    string arch;

    @("Define the specified `debug` version identifier when building - can be used multiple times")
    @("d|debug")
    string[] debugVersions;
    
    @(
        "Define the specified `version` identifier when building - can be used multiple times."~
        "Use sparingly, with great power comes great responsibility! For commonly used or combined versions "~
        "and versions that dependees should be able to use, create configurations in your package."
    ) @("d-version")
    string[] versions;

    @("Do not resolve missing dependencies before building")
    bool nodeps;

    @("Specifies the way the compiler and linker are invoked. Valid values:" ~
    "  separate (default), allAtOnce, singleFile") 
    @("build-mode")
    string buildMode;

    @("Treats the package name as a filename. The file must contain a package recipe comment. Specification: https://dub.pm/dub-guide/single/")
    string single;

    @("Shows redub version")
    @("version")
    bool version_;

    @("Deprecated option that does nothing.")
    @("force-remove")
    bool forceRemove;

    @("[Experimental] Filter version identifiers and debug version identifiers to improve build cache efficiency.")
    string[] filterVersions;

    @("Generates a bundle. Supported bundle types: none|macos|linux|android")
    @("bundle")
    BundleType bundle = BundleType.none;


    @("If a dub.selections.json is present, all non-path based packages are prefetched. Best for action runners.")
    bool prefetch;

    @("Set which target to build. target json example definition: \"targets\": {\"windmd\": {\"compiler\": \"dmd\"}}")
    string target;
}


struct DubBuildArguments
{
    @("Builds the project in the temp folder if possible.")
    @("temp-build")
    bool tempBuild;

    @("Use rdmd instead of directly invoking the compiler")
    bool rdmd;

    @("Uses breadth first search for source files, replicating how dub adds files to project. Might be a little slower")
    bool breadth;

    @("Lists the available build types and which one is the default.")
    @("print-builds")
    bool printBuilds;


    @("Forces a recompilation even if the target is up to date")
    @("f|force")
    bool force;

    @(`Automatic yes to prompts. Assume "yes" as answer to all interactive prompts.`)
    @("y/yes")
    bool yes;

    @("Don't enter interactive mode.")
    @("n|non-interactive")
    bool nonInteractive;

    @("Allow the MSVC linker to do incremental linking (Windows only). Unrelated to --build-strategy. "~
    "Auto disables it when dependencies count >= 3. Supports |auto|on|off|")
    @("link-incremental")
    Inference linkIncremental;

    @("Build parallelization type. Supported options are |auto|full|leaves|no|. Default being auto. Full will attempt "~ 
    " to build every dependency at the same time. Leaves will build in parallel the dependencies that has no dependency. No will "~
    " build in single thread."
    )
    @("parallel")
    ParallelType parallel;

    @(
        "Root build strategy: |auto|full-once|incremental-once|incremental-parallel|full-parallel|. Overrides the project's redub config.\n"~
        "  strategy              incremental  processes                          link\n"~
        "  full-once             no           1 compiler                         same invocation\n"~
        "  incremental-once      yes          1 compiler + 1 linker              separate\n"~
        "  incremental-parallel  yes          N compilers (1 per module) + link  separate\n"~
        "  full-parallel         no           N compilers (1 per module) + link  separate\n"~
        "  auto(default)         picks full-once or incremental-parallel from module count/weight;\n"~
        "                         fewer than 4 cores picks incremental-once.\n"~
        "  link is separate whenever per-module objects are reused"
    )
    @("build-strategy")
    string buildStrategy;

    @("Disable passive build timing collection.")
    @("no-build-stats")
    bool noBuildStats;

    @("(Obsolete) Write a compiler .deps file. The incremental build uses redub's own parser instead.")
    @("output-deps")
    bool outputDeps;

    @("Tries to build the whole project in a single compiler run")
    bool combined;

    @("Build all dependencies, even when main target is a static library.")
    bool deep;
}



auto betterGetopt(T)(ref string[] args, out T opts) if(is(T == struct))
{
    import std.getopt;
    alias _ = opts;
    return mixin("getopt(args, " ~ genGetoptCall!(T)("_") ~ ")");
}

private string genGetoptCall(T)(string memberName)
{
    import std.traits:isFunction;
    string ret;

    static foreach(mem; __traits(allMembers, T))
    {{
        alias member = __traits(getMember, T, mem);
        static if(!isFunction!(typeof(member)))
        {
            static if(is(typeof(member) == struct))
            {
                ret~= genGetoptCall!(typeof(member))(memberName~"."~mem);
            }
            else
            {
                alias att = __traits(getAttributes, member);
                static if(att.length == 2) 
                    ret~= att[1].stringof ~ ", "~att[0].stringof;
                else
                    ret~= mem.stringof~", "~att[0].stringof;
                ret~=", &"~memberName~"."~mem~", ";
            }
        }
    }}
    return ret;
}