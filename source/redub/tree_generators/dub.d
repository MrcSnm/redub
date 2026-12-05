module redub.tree_generators.dub;
import redub.logging;
import redub.buildapi;
import redub.package_searching.dub;
import redub.package_searching.entry;
import redub.parsers.automatic;

/**
 * This function receives an already parsed project (BuildRequirements) and finishes parsing
 * its dependees. While it parses them, it also merges the root build flags with their dependees and
 * does that recursively.
 *
 * If a project with the same name is found, it is merged with its existing counterpart
 *
 * It also clears the jsonCache so it is better suited for a library
 *
 * Params:
 *   req = Root project to build
 *   info = Compilation information for parsing dependencies
 *   configOverrides = Forces the configuration selected for a dependency. The key is
 *   the package name, optionally with a sub package (e.g. "renderer:gl").
 * Returns: A tree out of the BuildRequirements, with all its compilation flags merged. It is the final step
 * before being able to correctly use the compilation flags
 */
ProjectNode getProjectTree(RootParseResult res, string[string] configOverrides = null)
{
    import redub.parsers.json;
    import std.datetime.stopwatch;
    ProjectNode tree = new ProjectNode(res.mainRequirement, false, res.targetRequirement, true);
    string[string] subConfigs = res.mainRequirement.getSubConfigurations;
    ProjectNode[string] visited;
    ProjectNode[] queue = [tree];
    StopWatch treeSw = StopWatch(AutoStart.yes);
    getProjectTreeImpl(queue, res, subConfigs, configOverrides, visited);
    if(hasLogLevel(LogLevel.vverbose))
        infos("Project tree built in ", treeSw.peek.total!"msecs", "ms");

    if(configOverrides.length)
    {
        import redub.api : RedubException;
        bool[string] presentPackages;
        foreach(node; tree.collapse)
            presentPackages[node.name] = true;
        foreach(packageName; configOverrides.byKey)
            if(packageName !in presentPackages)
                throw new RedubException("Package '"~packageName~"', marked for configuration override, is not present in the dependency graph.");
    }

    StopWatch cycleSw = StopWatch(AutoStart.yes);
    detectCycle(tree);
    if(hasLogLevel(LogLevel.vverbose))
        infos("Cycle detection took ", cycleSw.peek.total!"msecs", "ms");

    StopWatch sw = StopWatch(AutoStart.no);
    if(hasLogLevel(LogLevel.vverbose))
        sw.start();
    tree.finish(res.targetCompilationInfo.targetOS, res.targetCompilationInfo.isa);
    if(hasLogLevel(LogLevel.vverbose))
        infos("Tree Merged: '", tree.name, "' merged in ", sw.peek.total!"msecs", "ms");
    clearRecipeCaches();
    return tree;
}   


void detectCycle(ProjectNode t)
{
    import redub.api;
    bool[ProjectNode] visited;
    bool[ProjectNode] inStack;
    ProjectNode[] path;

    ProjectNodeDfs dfs;
    dfs.reset(t);
    visited[t] = true;
    inStack[t] = true;
    path ~= t;

    while(!dfs.empty)
    {
        auto ref frame = dfs.top;
        if(frame.nextChild >= frame.node.dependencies.length)
        {
            path = path[0 .. $ - 1];
            inStack.remove(frame.node);
            dfs.pop();
            continue;
        }

        ProjectNode n = frame.node.dependencies[frame.nextChild];
        frame.nextChild = frame.nextChild + 1;
        if(!(n in visited))
        {
            visited[n] = true;
            inStack[n] = true;
            path ~= n;
            dfs.push(n);
        }
        else if(n in inStack)
        {
            string printCycle;
            foreach(c; path)
            {
                printCycle~= c.name~"->";
            }
            return throw new BuildException("Found a cycle at "~printCycle~n.name);
        }
    }
}

/**
 * Params:
 *   queue = A queue for breadth first traversal
 *   info = Compiler information for parsing nodes
 *   subConfigurations = A map of subConfiguration[dependencyName] for mapping sub configuration matching
 *   configOverrides = A map of configuration[dependencyName] which takes precedence over
 *   both subConfigurations and the dependency's own configuration.
 *   visited = Cache for unique matching
 *   for saving CPU and memory instead of needing to recursively iterate all the time.
 *   This was moved here because it already implements the `visited` pattern inside the tree,
 *   so it is an assumption that can be made to make it slightly faster. Might be removed
 *   if it makes code comprehension significantly worse.
 *
 * Returns:
 */
private void getProjectTreeImpl(
    ref ProjectNode[] queue,
    RootParseResult res,
    string[string] subConfigurations,
    string[string] configOverrides,
    ref ProjectNode[string] visited, 
)
{
    while(queue.length != 0)
    {
        ProjectNode node = queue[0];
        foreach(dep; node.requirements.dependencies)
        {
            if(dep.isSubConfigurationOnly || dep.isOptional)
                continue;
            ProjectNode* visitedDep = dep.name in visited;
            ProjectNode depNode;
            if(dep.name in configOverrides)
                dep.subConfiguration = BuildRequirements.Configuration(configOverrides[dep.name], false);
            else if(dep.subConfiguration.isDefault && dep.name in subConfigurations)
                dep.subConfiguration = BuildRequirements.Configuration(subConfigurations[dep.name], false);
            if(visitedDep)
            {
                depNode = *visitedDep;

                if(!dep.isOptional && depNode.isOptional)
                {
                    depNode.makeRequired();
                    infos("Optional Included: ", dep.name);
                }
                ///When found 2 different packages requiring a different dependency subConfiguration
                /// and the new is a default one.
                if(visitedDep.requirements.configuration != dep.subConfiguration && !dep.subConfiguration.isDefault)
                {
                    BuildRequirements depConfig = parseDependency(dep, node.requirements, res.targetCompilationInfo);
                    if(visitedDep.requirements.targetConfiguration != depConfig.targetConfiguration)
                    {
                        //Print merging different subConfigs?
                        visitedDep.removeAllDependencies();
                        visitedDep.requirements = mergeDifferentSubConfigurations(
                            visitedDep.requirements,
                            depConfig
                        );
                        queue ~= depNode;
                    }
                }
                else if(visitedDep.requirements.version_ != dep.version_)
                {
                    // error("Found different versions to parse: ", visitedDep.name, " ", visitedDep.requirements.version_, "  vs ", dep.version_);
                    BuildRequirements depConfig = parseDependency(dep, node.requirements, res.targetCompilationInfo);
                    ///The new version may have a different dependency set. Drop the
                    ///old edges and let the queue parse the new recipe.
                    visitedDep.removeAllDependencies();
                    visitedDep.requirements = depConfig;
                    queue ~= depNode;
                }

            }
            else
            {
                depNode = new ProjectNode(parseDependency(dep, node.requirements, res.targetCompilationInfo), dep.isOptional, res.targetRequirement, false);
                if(dep.name != depNode.name)
                {
                    import redub.api;
                    throw new BuildException("Dependency '"~dep.name~"' specified at path '"~dep.path~"' matches '"~depNode.name~"'. The dependency name should correctly match the one found at that path.");
                }
                ///TODO: Improve dependency cycle detection
                if(dep.name == node.name)
                {
                    import redub.api;
                    throw new BuildException("Package '"~dep.name~"' at path '"~dep.path~"' can't depend on itself.");
                }
                subConfigurations = depNode.requirements.mergeSubConfigurations(subConfigurations);
                visited[dep.name] = depNode;
                queue~= depNode;
            }
            node.addDependency(depNode);
        }

        queue = queue[1..$];
    }
}


private BuildRequirements parseDependency(const ref Dependency dep, const ref BuildRequirements parent, const ref CompilationInfo info)
{
    import redub.package_searching.cache;
    import redub.logging;
    import std.datetime.stopwatch;

    StopWatch sw = StopWatch(AutoStart.no);

    if(getLogLevel() >= LogLevel.vverbose)
    {
        sw.start();
        vvlog("Parsing ",parent.name, "->", dep.name, " ", dep.version_);
    }

    string subPkg = dep.pkgInfo.isInternalSubPackage ? dep.subPackage : null;
    string parentName = dep.subPackage ? dep.parentName : null;
    BuildRequirements depReq = parseProjectCommon(dep.pkgInfo.path, info, dep.subConfiguration, subPkg, null, parentName, false, dep.isTarget, dep.version_);
    if(getLogLevel() >= LogLevel.vverbose)
    {
        infos(dep.name, " parsed in ", sw.peek.total!"msecs", "ms");
    }
    return depReq;
}


private BuildRequirements mergeDifferentSubConfigurations(ref BuildRequirements existingReq, ref BuildRequirements newReq)
{
    import redub.api;
    if(existingReq.configuration.isDefault)
        return newReq;
    throw new BuildException(
        "Error in project: '"~existingReq.name~"' Can't merge different subConfigurations at this " ~
        "moment: "~existingReq.targetConfiguration~ " vs " ~ newReq.targetConfiguration
    );
}

void printProjectTree(ProjectNode root)
{
    bool[ProjectNode] visit;
    void printProjectTreeImpl(ProjectNode node, int depth, ref bool[ProjectNode] visited)
    {
        info("\t".repeat(depth), node.name, " [", node.requirements.configuration.name, "] ", node.requirements.version_);
        if(!(node in visited))
        {
            foreach(dep; node.dependencies)
                printProjectTreeImpl(dep, depth+1, visited);
        }
        visited[node] = true;
    }

    printProjectTreeImpl(root, 0, visit);
}

string repeat(string v, int n)
{
    if(n <= 0) return null;
    char[] ret = new char[](v.length*n);
    foreach(i; 0..n)
        ret[i*v.length..(i+1)*v.length] = v[];
    return cast(string)ret;
}