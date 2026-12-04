module redub.building.cache;
public import redub.tooling.compiler_identification;
public import redub.libs.adv_diff.files;
public import std.int128;
import redub.api;
import redub.buildapi;
import redub.building.cache_binary;
import std.path;

// import std.json;
import redub.command_generators.commons;

///Maximum number of dirty paths the cache diff keeps. Above this we do a full rebuild.
public enum MAX_DIRTY_FILES = 256;

enum CACHE_FOLDER_NAME = ".redub";
enum BIN_CACHE_FOLDER = "bin";

Int128 toInt128(string input)
{
    if (input.length == 0)
        throw new Exception("Tried to send an empty string to convert.");
    Int128 ret;
    bool isNegative;
    if (input[0] == '-')
    {
        input = input[1 .. $];
        isNegative = true;
    }
    foreach (c; input)
    {
        if (c < '0' || c > '9')
            throw new Exception("Input string " ~ input ~ " is not a number.");
        int digit = c - '0';
        Int128 newResult = ret * 10 + digit;
        if (newResult < ret)
            throw new Exception("Input string " ~ input ~ " is too large for an Int128");
        ret = newResult;
    }
    return isNegative ? ret * -1 : ret;
}

struct CompilationCache
{
    ///Key for finding the cache
    string requirementCache;
    string rootHash;
    private AdvCacheFormula formula;
    private AdvCacheFormula copyFormula;
    private AdvCacheFormula sharedFormula;
    bool fromGlobal;

    const(AdvCacheFormula) getSharedFormula() const
    {
        return sharedFormula;
    }

    static CompilationCache make(string requirementCache,
        string mainPackHash,
        const BuildRequirements req,
        CompilationInfo s,
        const(AdvCacheFormula)* existing,
        AdvCacheFormula* preprocessed
        )
    {
        return CompilationCache(requirementCache, mainPackHash, getCompilationCacheFormula(req, mainPackHash, s, existing, preprocessed), getCopyCacheFormula(mainPackHash, req, s, existing, preprocessed));
    }

    /**
     *
     * Params:
     *   rootHash = The root BuildRequirements hash
     *   req = The BuildRequirements in which it will calculate the hash to find its cache
     *   s = CompilationInfo for getting the hash
     *   sharedFormula = Holds the formula for the entire compilation cache.
     * Returns: The compilation cache found inside .redub folder.
     */
    static CompilationCache get(string rootHash, const BuildRequirements req, CompilationInfo s, ref AdvCacheFormula sharedFormula)
    {
        import std.file : exists;

        string reqCache = req.extra.isRoot ? rootHash : hashFrom(req.cfg, s, false);
        CacheFileData* c = getCache(rootHash);
        CacheRequirementEntry* targetCache = reqCache in c.requirements;
        bool loadedDepCache;

        ///A package's own cache file is the authority for what its artifact was
        ///built from. The root/shared formula is refreshed from the live scan on
        ///every build, so reading it back here would make the "previous state"
        ///equal to the current one and hide dependency source changes forever.
        if (!req.extra.isRoot && exists(getCacheFilePath(reqCache)))
        {
            CacheFileData* depCache = getCache(reqCache);
            if (reqCache in depCache.requirements)
            {
                c = depCache;
                targetCache = reqCache in c.requirements;
                loadedDepCache = true;
            }
        }

        bool fromGlobal = loadedDepCache || (!req.extra.isRoot && rootHash == reqCache);

        if (sharedFormula.isEmptyFormula)
        {
            if (c.fullFormula.isEmptyFormula)
                return CompilationCache(reqCache, rootHash, AdvCacheFormula.init, AdvCacheFormula.init, sharedFormula, fromGlobal);
            sharedFormula = c.fullFormula;
        }
        else if (fromGlobal)
            mergeFormula(sharedFormula, c.fullFormula);

        if (!targetCache)
            return CompilationCache(reqCache, rootHash, AdvCacheFormula.init, AdvCacheFormula.init, sharedFormula, fromGlobal);

        ///Use the dependency's own last-build snapshot as the "previous" side of
        ///the diff instead of the shared formula that tracks the live scan.
        AdvCacheFormula* previous = loadedDepCache && !c.fullFormula.isEmptyFormula
            ? &c.fullFormula
            : &sharedFormula;

        import redub.logging;
        try
            return CompilationCache(reqCache, rootHash,
                formulaFromSimple(targetCache.compileFormula, *previous),
                formulaFromSimple(targetCache.copyFormula, *previous),
                sharedFormula,
                fromGlobal);
        catch (Exception e)
        {
            error("Cache is corrupted, regenerating...");
            return CompilationCache(reqCache, rootHash, AdvCacheFormula.init, AdvCacheFormula.init, sharedFormula, fromGlobal);
        }
    }

    /**
     *
     * Params:
     *   req = Requirement to generate hash
     *   compiler = Compiler to generate hash
     *   target = Target to generate hash
     *   cache = Optional argument which stores precalculated results
     * Returns: isCompilationUpToDate
     */
    bool isCompilationUpToDate(const BuildRequirements req, CompilationInfo s, AdvCacheFormula* preprocessed, out string[MAX_DIRTY_FILES] diffs, out size_t diffCount) const
    {
        if(requirementCache != hashFrom(req, s))
            return false;
        if(!cacheArtifactsMatch(req, s))
            return false;
        AdvCacheFormula otherFormula = getCompilationCacheFormula(req, rootHash, s, &sharedFormula, preprocessed);
        string[] sink = diffs;
        formula.diffStatus(otherFormula, sink, diffCount);
        return diffCount == 0;
    }

    /**
     *
     * Params:
     *   req = Requirement to generate hash
     *   compiler = Compiler to generate hash
     *   target = Target to generate hash
     *   cache = Optional argument which stores precalculated results
     * Returns: isCompilationUpToDate
     */
    bool needsNewCopy(const BuildRequirements req, CompilationInfo s, AdvCacheFormula* preprocessed, out string[MAX_DIRTY_FILES] diffs, out size_t diffCount) const
    {
        ///The copy decision compares the delivered artifact against the one the
        ///build produced in the cache. The recorded formula only diffs the output
        ///against its own past, so a copy that failed (missing/inaccessible target,
        ///or a size change) would stay invisible forever.
        if(!artifactsMatchCache(req, s))
            return true;
        if(copyFormula.isEmptyFormula)
            return false;
        AdvCacheFormula otherFormula = getCopyCacheFormula(rootHash, req, s, &sharedFormula, preprocessed);
        string[] sink = diffs;
        copyFormula.diffStatus(otherFormula, sink, diffCount);
        return diffCount != 0;
    }

    ///Returns: true when the artifacts still in the build cache match the size
    ///recorded when they were built. The directory scan reuses hashes by time and
    ///may report stale sizes, so a corrupted cached artifact could otherwise be
    ///copied over a good output (or accepted as up-to-date).
    private bool cacheArtifactsMatch(const BuildRequirements req, CompilationInfo s) const
    {
        if(!req.cfg.targetType.hasBuildableOutput)
            return true;
        import std.path : buildNormalizedPath, baseName;
        string cacheDir = getCacheOutputDir(rootHash, req, s);
        const(AdvDirectory)* dir = cacheDir in formula.directories;
        if(dir is null)
            return true;
        foreach(artifact; getExpectedArtifacts(req, s.targetOS, s.isa))
        {
            string name = baseName(artifact);
            const(AdvFile)* recorded = name in dir.files;
            if(recorded is null)
                continue;
            string cached = buildNormalizedPath(cacheDir, name);
            ulong cachedSize;
            if(!fileSize(cached, cachedSize) || cachedSize != recorded.size)
                return false;
        }
        return true;
    }

    ///Returns: true when every delivered artifact matches its counterpart in the
    ///build cache. Reuses requirementCache (validated == hashFrom by the caller)
    ///so an up-to-date build does not recompute the requirement hash per package.
    private bool artifactsMatchCache(const BuildRequirements req, CompilationInfo s) const
    {
        if(!req.cfg.targetType.hasBuildableOutput)
            return true;
        import std.path : buildNormalizedPath;
        string cacheKey = req.extra.isRoot ? rootHash : requirementCache;
        string cacheDir = buildNormalizedPath(getCacheFolder, cacheKey, requirementCache);
        return outputMatchesCacheInDir(cacheDir, req, s);
    }
}

///Returns: true when every delivered artifact matches the one produced in the
///build cache (existence and size). Used after a build to decide the exit code:
///a build whose artifact could not be written to the output is not successful.
bool outputMatchesCache(string mainPackHash, const BuildRequirements req, CompilationInfo s)
{
    if(!req.cfg.targetType.hasBuildableOutput)
        return true;
    return outputMatchesCacheInDir(getCacheOutputDir(mainPackHash, req, s), req, s);
}

///Returns: false when the path can't be stat'ed (missing, etc.).
private bool fileSize(string path, out ulong size)
{
    import std.file : getSize;
    try
    {
        size = getSize(path);
        return true;
    }
    catch(Exception)
        return false;
}

private bool outputMatchesCacheInDir(string cacheDir, const BuildRequirements req, CompilationInfo s)
{
    import std.path : buildNormalizedPath, baseName;

    foreach(artifact; getExpectedArtifacts(req, s.targetOS, s.isa))
    {
        string cached = buildNormalizedPath(cacheDir, baseName(artifact));
        ulong cachedSize;
        if(!fileSize(cached, cachedSize))
            continue;
        ulong artifactSize;
        if(!fileSize(artifact, artifactSize) || artifactSize != cachedSize)
            return false;
    }
    return true;
}

void mergeFormula(ref AdvCacheFormula target, const ref AdvCacheFormula source, bool overwrite = false)
{
    foreach (string name, const AdvDirectory d; source.directories)
        if (overwrite || !(name in target.directories))
            target.directories[name] = cast() d;
    foreach (string name, const AdvFile f; source.files)
        if (overwrite || !(name in target.files))
            target.files[name] = cast() f;
}

/**
 * Params:
 *   root =
 * Returns: Current cache status from root, without modifying it
 */
CompilationCache[] cacheStatusForProject(ProjectNode root, CompilationInfo s, out AdvCacheFormula sharedFormula)
{
    CompilationCache[] cache = new CompilationCache[](root.collapse.length);
    string rootCache = hashFrom(root.requirements, s);
    int i = 0;
    foreach (const ProjectNode node; root.collapse)
        cache[i++] = CompilationCache.get(rootCache, node.requirements, s, sharedFormula);
    return cache;
}

/**
 * This function mutates the ProjectNode's isUpToDate property. It checks the entire tree
 * if it is not up to date, when it is not, it invalidates itself and all their parents.
 * It requires the existing cache status for the project and then, starts comparing, with its current
 * situation
 * Params:
 *   root = Project root for traversing
 *   s = The session on which the cache should be invalidated
 *   sharedFormula = Used later for not needing to recalculate hash from files which didn't change.
 *   preprocessed = Source/import directories already scanned during invalidation, reused by the build.
 */
void invalidateCaches(ProjectNode root, CompilationInfo s, out AdvCacheFormula sharedFormula, out AdvCacheFormula preprocessed)
{
    import std.datetime.stopwatch;
    import std.file : exists;
    import redub.logging;
    StopWatch sw = StopWatch(AutoStart.yes);
    string rootHash = hashFrom(root.requirements, s);
    CompilationCache[] cacheStatus = cacheStatusForProject(root, s, sharedFormula);
    import std.algorithm.comparison: min;
    ptrdiff_t i = cacheStatus.length;

    string[MAX_DIRTY_FILES] dirtyFiles;
    size_t dirtyCount;

    foreach_reverse (ProjectNode n; root.collapse)
    {
        --i;
        if (!n.isUpToDate)
            continue;
        bool upToDate = cacheStatus[i].isCompilationUpToDate(n.requirements, s, &preprocessed, dirtyFiles, dirtyCount);
        if (upToDate && cacheStatus[i].fromGlobal)
            updateCache(rootHash, cacheStatus[i], false);
        if (!upToDate && !n.isRoot && !cacheStatus[i].fromGlobal && exists(getCacheFilePath(cacheStatus[i].requirementCache)))
        {
            CompilationCache globalCache = CompilationCache.get(cacheStatus[i].requirementCache, n.requirements, s, sharedFormula);
            if (globalCache.isCompilationUpToDate(n.requirements, s, &preprocessed, dirtyFiles, dirtyCount))
            {
                cacheStatus[i] = globalCache;
                updateCache(rootHash, globalCache, false);
                upToDate = true;
            }
        }
        if (!upToDate)
        {
            n.setFilesDirty(dirtyFiles[0..min(dirtyCount, MAX_DIRTY_FILES)]);
            n.setDirtyTruncated(dirtyCount > MAX_DIRTY_FILES);
            n.invalidateCache();
            continue;
        }
        if(cacheStatus[i].needsNewCopy(n.requirements, s, &preprocessed, dirtyFiles, dirtyCount))
            n.setCopyEnough(dirtyFiles[0..min(dirtyCount, MAX_DIRTY_FILES)]);
    }
    vvlog("Cache invalidation took ", sw.peek.total!"msecs", "ms");
}

ubyte[] hashFunction(const ubyte[] input, ref ubyte[8] output)
{
    import xxhash3;

    XXH_64 xxh;
    xxh.put(cast(const ubyte[]) input);

    auto hash = xxh.finish;
    output[] = hash[];
    return output;
}

/**
 *
 * Params:
 *   req = The requirements to generate
 *   compiler = Using compiler
 *   os = The target os is important for the cache so it doesn't build the same files, same configuration but different OS
 *   isa = ISA is important as one may build other ISA for the same OS
 *   isRoot = This one may include less information. This allows more cache to be reused while keeping the smaller pieces of cache more restrained.
 * Returns: The hash.
 */
string hashFrom(const BuildConfiguration cfg, CompilationInfo session, bool isRoot)
{
    import std.conv : to;
    import xxhash3;

    XXH_64 xxh;
    xxh.start();

    void putString(string value)
    {
        xxh.put(cast(ubyte[]) (value.length.to!string));
        xxh.put(cast(ubyte[]) value);
    }

    putString(cfg.getCompiler(session.compiler).versionString);
    xxh.put(cast(ubyte)session.targetOS);
    xxh.put(cast(ubyte)session.isa);
    enum outputAffectingFlags = BuildConfigurationFlags.syntaxOnly
        | BuildConfigurationFlags.preservePath
        | BuildConfigurationFlags.outputsDeps;
    xxh.put(cast(ushort)(cfg.flags & outputAffectingFlags));
    ///The one-shot build does not fill the per-module object cache, so the root
    ///must use a distinct key. Dependencies ignore the strategy entirely.
    if(isRoot)
        xxh.put(cast(ubyte)(cfg.buildStrategy == BuildStrategy.fullOnce));
    // xxh.put(cast(ubyte[])req.targetConfiguration);
    // xxh.put(cast(ubyte[])req.version_);

    static foreach (i, v; BuildConfiguration.tupleof)
    {
        {
            bool isExcluded = attrIncludesUDA!(cacheExclude, __traits(getAttributes, v));
            bool isExcludedFromRoot = attrIncludesUDA!(excludeRoot, __traits(getAttributes, v));
            if (!(isExcluded || (isRoot && isExcludedFromRoot)))
            {
                static if (is(typeof(v) == string))
                    putString(cfg.tupleof[i]);
                else static if (is(typeof(v) == string[]))
                {
                    foreach (element; cfg.tupleof[i])
                        putString(element);
                }
                else
                    putString(cfg.tupleof[i].to!string);
            }
        }
    }

    return xxh.finish().toHexString.idup;
}

string hashFrom(const BuildRequirements req, CompilationInfo s)
{
    return hashFrom(req.cfg, s, req.extra.isRoot);
}

DirectoryFilterType filterTypeFromCompiler(const ref BuildRequirements cfg, const CompilationInfo s )
{
    CompilerBinary b = cfg.getCompiler(s.compiler);

    final switch(b.compiler) with(AcceptedCompiler)
    {
        case dmd, ldc2, nmc: return DirectoryFilterType.d;
        case gcc: return DirectoryFilterType.c;
        case gxx: return DirectoryFilterType.cpp;
        case clangxx: return DirectoryFilterType.cpp;
        case clang, cl: return DirectoryFilterType.cpp;
        case invalid: return DirectoryFilterType.none;
    }
}

/**
 * This function will generate a formula based on its inputs. Every dependency will check for its output artifact. This is the most reliable way
 * to build across multiple compilers and configurations without having a separate cache.
 * Params:
 *   req = The requirements will load adv_diff with the paths to watch for changes
 *   target = Target is important for knowing how the library is called
 *   existing = Reuses the hash of the existing calculated if the file hasn't changed
 *   preprocessed = This will store calculations on an AdvCacheFormula, so, subsequent checks are much faster
 *   isRoot = Used to calculate some of the output directories.
 * Returns: A new AdvCacheFormula
 */
AdvCacheFormula getCompilationCacheFormula(const BuildRequirements req, string mainPackHash, CompilationInfo s, const(AdvCacheFormula)* existing, AdvCacheFormula* preprocessed)
{
    import std.algorithm.iteration, std.array, std.path;

    string cacheDir = getCacheOutputDir(mainPackHash, req, s);

    string[] dirs = [cacheDir];
    if(req.getCompiler(s.compiler).isDCompiler)
        dirs~= getObjectDir(cacheDir);

    ///sourcePaths is not guaranteed to be inside importDirectories. Users may compile
    ///a source directory while only exposing a different directory for imports.
    string[] sourcePaths;
    foreach(path; req.cfg.sourcePaths)
    {
        bool alreadyWatched;
        foreach(importPath; req.cfg.importDirectories)
            if(importPath == path)
            {
                alreadyWatched = true;
                break;
            }
        if(!alreadyWatched)
            sourcePaths~= path;
    }

    ///Output directories change during the build, so they must be rescanned instead of reused.
    if(preprocessed !is null)
        foreach(dir; dirs)
            preprocessed.directories.remove(dir);

    return AdvCacheFormula.make(
        &hashFunction,
        [
            DirectoriesWithFilter(req.cfg.importDirectories, filterTypeFromCompiler(req, s), req.cfg.excludeSourceFiles),
            DirectoriesWithFilter(sourcePaths, filterTypeFromCompiler(req, s), req.cfg.excludeSourceFiles),
            DirectoriesWithFilter(req.cfg.stringImportPaths, DirectoryFilterType.none, null, false),
            DirectoriesWithFilter(dirs, DirectoryFilterType.none, null, true) //Use simplified hashing for other object dirs
        ], ///This is causing problems when using subPackages without output path, they may clash after
        // the compilation is finished. Solving this would require hash calculation after linking
        joiner([
            req.cfg.sourceFiles,
            req.cfg.filesToCopy, req.cfg.extraDependencyFiles,
            req.cfg.targetIcon
        ]),
        existing,
        preprocessed,
        false,
        false
    );
}

string getCacheOutputDir(string mainPackHash, const BuildRequirements req, CompilationInfo s)
{
    import redub.misc.path;
    if(mainPackHash.length == 0)
        throw new Exception("No hash.");
    string reqHash = hashFrom(req, s);
    string cacheKey = req.extra.isRoot ? mainPackHash : reqHash;
    return redub.misc.path.buildNormalizedPath(getCacheFolder, cacheKey, reqHash);
}

string getCacheOutputDir(string mainPackHash, const BuildConfiguration cfg, CompilationInfo s, bool isRoot)
{
    import redub.misc.path;
    if(mainPackHash.length == 0)
        throw new Exception("No hash.");
    string reqHash = hashFrom(cfg, s, isRoot);
    string cacheKey = isRoot ? mainPackHash : reqHash;
    return redub.misc.path.buildNormalizedPath(getCacheFolder, cacheKey, reqHash);
}


/**
 * Stores the output artifact directory. Used for saving artifacts elsewhere and simply copying if they are already up to date.
 * Params:
 *   mainPackHash = The root cache on which this formula was built with. It is used for finding the output directory.
 *   req = The requirements will load adv_diff with the paths to watch for changes
 *   s = The session in which the compilation is happening
 *   existing = Reuses the hash of the existing calculated if the file hasn't changed
 *   preprocessed = This will store calculations on an AdvCacheFormula, so, subsequent checks are much faster
 * Returns: A new AdvCacheFormula
 */
AdvCacheFormula getCopyCacheFormula(string mainPackHash, const BuildRequirements req, CompilationInfo s, const(AdvCacheFormula)* existing, AdvCacheFormula* preprocessed)
{
    import std.algorithm.iteration, std.array, std.path;


    string[] extraRequirements = [];
    if (req.cfg.targetType.isLinkedSeparately)
        extraRequirements = req.extra.librariesFullPath.map!(
            (libPath) => getLibraryPath(libPath, req.cfg.outputDirectory, s.targetOS)).array;

    return AdvCacheFormula.make(
        &hashFunction,//DO NOT use sourcePaths since importPaths is always custom + sourcePaths
        [DirectoriesWithFilter([], DirectoryFilterType.none)],
        joiner([getExpectedArtifacts(req, s.targetOS, s.isa), extraRequirements]),
        existing,
        preprocessed,
        true,
        false
    );
}

string[] updateCache(string rootCache, const CompilationCache cache, bool writeGlobal = true)
{
    CacheRequirementEntry entry = CacheRequirementEntry(
        simpleFromFormula(cache.formula),
        simpleFromFormula(cache.copyFormula)
    );
    getCache(rootCache).requirements[cache.requirementCache] = entry;

    if (writeGlobal && cache.requirementCache != rootCache)
    {
        CacheFileData depData;
        depData.fullFormula.contentHash = cache.formula.contentHash;
        mergeFormula(depData.fullFormula, cache.formula, true);
        mergeFormula(depData.fullFormula, cache.copyFormula, true);
        depData.requirements[cache.requirementCache] = entry;
        writeCacheFile(getCacheFilePath(cache.requirementCache), depData);
    }
    return null;
}

/**
 *
 * Params:
 *   rootCache = Root hash requirement to save
 *   fullCache = The full AdvCacheFormula that were shared during execution. Will be dumped and saved as a simple
 */
void updateCacheOnDisk(string rootCache, AdvCacheFormula* fullCache, const(AdvCacheFormula)* sharedFormula)
{
    CacheFileData* cache = getCache(rootCache);
    assert(fullCache !is null, "Full cache can't be null");
    if(!fullCache.isEmptyFormula)
    {
        mergeFormula(*fullCache, *sharedFormula);

        //Full cache doesn't need to have a hash calculation because it will never be used.
        // fullCache.recalculateHash(&hashFunction);
        cache.fullFormula = *fullCache;
    }

    writeCacheFile(getCacheFilePath(rootCache), *cache);
}


///Loads the previous full formula so a forced build can still reuse file hashes.
AdvCacheFormula loadExistingSharedFormula(ProjectNode root, CompilationInfo s)
{
    return getCache(hashFrom(root.requirements, s)).fullFormula;
}

private __gshared CacheFileData[string] cacheFiles;
private CacheFileData* getCache(string rootCache)
{
    static import std.file;
    string folder = getCacheFolder;
    import redub.meta;
    import redub.logging;

    if(cacheFiles == cacheFiles.init)
    {
        ///Deletes the cache folder if the version is different from the current one.
        if(getExistingRedubVersion() != RedubVersionOnly && std.file.exists(folder))
        {
            info("Different redub version. Cleaning cache folder.");
            std.file.rmdirRecurse(folder);
        }
    }
    if (!std.file.exists(folder))
        std.file.mkdirRecurse(folder);

    string file = getCacheFilePath(rootCache);
    if (!std.file.exists(file))
    {
        CacheFileData empty;
        writeCacheFile(file, empty);
    }

    if (!(rootCache in cacheFiles))
    {
        try
            cacheFiles[rootCache] = readCacheFile(file);
        catch (Exception e)
        {
            CacheFileData empty;
            writeCacheFile(file, empty);
            cacheFiles[rootCache] = empty;
        }
    }

    return &cacheFiles[rootCache];
}

/**
*   Clears memory cache. This will allow to redub correctly identify files that changed in subsequent runs.
*/
void clearCompilationInfoCache()
{
    cacheFiles = null;
}

string getCacheFolder()
{
    import redub.misc.path;
    static string cacheFolder;
    if (!cacheFolder)
        cacheFolder = redub.misc.path.buildNormalizedPath(getDubWorkspacePath(), CACHE_FOLDER_NAME);
    return cacheFolder;
}

string getCacheFilePath(string rootCache)
{
    import redub.misc.path;
    return redub.misc.path.buildNormalizedPath(getCacheFolder, rootCache ~ ".bin");
}
