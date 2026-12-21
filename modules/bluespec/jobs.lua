local util = import("bluespec.util")
local tools = import("bluespec.tools")
local graphmod = import("bluespec.graph")
local cache = import("bluespec.cache")
local native = import("bluespec.native")
local resources = import("bluespec.resources")
local compiler = import("core.tool.compiler")
local linker = import("core.tool.linker")
local depend = import("core.project.depend")
local progress = import("utils.progress")
local pending_orders = {}
local package_flavor_contract = "bluespec-package-flavor-v1"
local systemc_isolation_contract = "bluespec-systemc-isolation-v1"
local neutral_demands = {}

-- A library reached through a backend only supplies that backend's package
-- view. A requested library (also through ordinary aggregators), or a check,
-- still demands neutral packages. Use Xmake's own root selection so default,
-- all-target and group builds agree with the graph it is constructing.
local function needs_neutral(target, jobgraph)
    local demands = neutral_demands[jobgraph]
    if not demands then
        demands = {}
        neutral_demands[jobgraph] = demands
        local visited = {}
        local function visit(current, neutral)
            local rule = current:data("bluespec.rule")
            if rule == "bluespec.check" then
                neutral = true
            elseif rule and rule ~= "bluespec.library" then
                neutral = false
            end
            local key = current:fullname() .. "/" .. tostring(neutral)
            if visited[key] then return end
            visited[key] = true
            if neutral and rule == "bluespec.library" then
                demands[current:fullname()] = true
            end
            -- deps()/orderdeps() are flattened transitive closures; walking
            -- those would bypass the backend that selected a library flavor.
            for _, depname in ipairs(current:get("deps") or {}) do
                visit(current:dep(depname), neutral)
            end
        end
        local option = import("core.base.option")
        local name, group = option.get("target"), option.get("group")
        if group then
            name = nil
            group = "^" .. path.pattern(group) .. "$"
        end
        local roots = import("private.action.build.target").get_root_targets(name, {group_pattern = group})
        for _, root in ipairs(roots) do visit(root, true) end
    end
    return demands[target:fullname()]
end

local function package_job(target, name, flavor)
    return target:fullname() .. "/bluespec/" .. (flavor and flavor .. "/" or "") .. "package/" .. name
end

local function backend_job(target, backend)
    return target:fullname() .. "/bluespec/backend/" .. backend
end

local function package_names(graph)
    local result = {}
    for _, name in ipairs(graph.order or {}) do
        if graph.owned and graph.owned[name] then
            table.insert(result, name)
        end
    end
    table.sort(result)
    return result
end

local function dictionary_keys(values)
    local result = {}
    for key in pairs(values or {}) do
        table.insert(result, key)
    end
    table.sort(result)
    return result
end

-- Backend-neutral packages are useful checks, but imported synthesize modules
-- retain their boundaries only when compiled for the consuming BSC backend.
-- These private views reuse the prepared import graph; they never rescan or
-- expose dependency sources to the compiler. Component/flavor/package paths
-- and job names let all consumers share the same native dependency jobs.
local function package_view(target, graph, flavor)
    local views = target:data("bluespec.package_views") or {}
    if views[flavor] and views[flavor].base_fingerprint == graph.fingerprint then
        return views[flavor]
    end
    local view = table.clone(graph)
    view.flavor = flavor
    view.base_fingerprint = graph.fingerprint
    view.fingerprint = graph.fingerprint .. "|" .. package_flavor_contract .. "|" .. flavor
    view.packages, view.providers, view.provider_views, view.package_dirs = {}, {}, {}, {}
    view.owned = table.clone(graph.owned)
    -- An endpoint root is compiled with -g in its private elaboration job.
    -- Without that top context, otherwise valid modules can be too general
    -- for a fixed Module child. Imported library packages retain their jobs.
    if target:data("bluespec.rule") ~= "bluespec.library" then
        view.owned[graph.root_name] = nil
        view.fingerprint = view.fingerprint .. "|bluespec-endpoint-root-v1"
    end
    views[flavor] = view
    target:data_set("bluespec.package_views", views)
    local removed_dirs = {[path.normalize(graph.output_dir)] = true}
    local search_dirs = {}
    local required = {}
    for name, package in pairs(graph.packages) do
        required[name] = true
        for dep in pairs(package.deps or {}) do required[dep] = true end
        view.packages[name] = table.clone(package)
        if view.owned[name] then
            local owned = view.packages[name]
            owned.output_dir = path.join(util.state_dir(target), "packages", flavor, name)
            owned.bo = path.join(owned.output_dir, name .. ".bo")
            owned.info_dir = path.join(owned.output_dir, "info")
            owned.rtl_dir = path.join(owned.output_dir, "rtl")
            owned.manifest = path.join(owned.output_dir, "outputs.lua")
            table.insert(view.package_dirs, owned.output_dir)
        elseif graph.owned[name] then
            -- Do not track a phantom intermediate .bo for the endpoint root.
            view.packages[name].bo = nil
        end
    end
    for name, provider in pairs(graph.providers or {}) do
        removed_dirs[path.normalize(provider.output_dir)] = true
        if required[name] then
            local owner = assert(import("core.project.project").target(provider.target),
                "missing Bluespec provider target " .. provider.target)
            local owner_graph = assert(graphmod.get(owner), "unprepared Bluespec provider " .. provider.target)
            local owner_view = package_view(owner, owner_graph, flavor)
            view.provider_views[provider.target] = {target = owner, graph = owner_view}
            local package = assert(owner_view.packages[name], "missing provider package " .. name)
            local replacement = table.clone(provider)
            replacement.bo = package.bo
            replacement.output_dir = package.output_dir
            replacement.manifest = package.manifest
            replacement.rtl_dir = package.rtl_dir
            replacement.flavor = flavor
            view.providers[name] = replacement
            -- Source records for external packages must not retain the neutral
            -- output, even when a partial scan supplied an associated source.
            if view.packages[name] then view.packages[name].bo = package.bo end
            table.join2(view.package_dirs, owner_view.package_dirs)
        end
    end
    for _, directory in ipairs(graph.search_dirs or {}) do
        if not removed_dirs[path.normalize(directory)] then
            table.insert(search_dirs, directory)
        end
    end
    view.package_dirs = util.unique_sorted(view.package_dirs)
    table.join2(search_dirs, view.package_dirs)
    view.search_dirs = util.unique_sorted(search_dirs)
    -- The top source may itself be supplied by a library. Explicit -g
    -- compilation must never rewrite a shared provider's package or manifest.
    view.output_dir = path.join(util.state_dir(target), "elaboration", flavor)
    view.info_dir = path.join(view.output_dir, "info")
    return view
end

local function package_outputs(package)
    return package.manifest and io.load(package.manifest) or nil
end

local function package_ready(package)
    if not util.artifact_complete(package.bo) then
        return false
    end
    if package.manifest then
        local outputs = package_outputs(package)
        if not outputs or #outputs == 0 then return false end
        for _, file in ipairs(outputs) do
            if not os.isfile(file) then return false end
        end
    end
    return true
end

local function complete_package(package)
    if package.manifest then
        local outputs = {package.bo}
        for _, pattern in ipairs({"*.ba", "rtl/*.v"}) do
            table.join2(outputs, os.files(path.join(package.output_dir, pattern)))
        end
        io.save(package.manifest, util.unique_sorted(outputs))
    end
    util.mark_artifact_complete(package.bo)
end

local function add_value(values, name, value)
    table.insert(values, name .. "=" .. tostring(value or ""))
end

-- Keep package invalidation at the same granularity as the BSC invocation.
-- File mtimes are tracked separately by depend.on_changed(); these values
-- describe everything structural that selects the source/provider closure or
-- changes the exact compile command.
local function package_depend_values(target, graph, name, package, program, args)
    local values = {"bluespec-package-depend-v4"}
    if graph.flavor then add_value(values, "flavor-contract", package_flavor_contract) end
    add_value(values, "target", graph.target)
    add_value(values, "package", name)
    add_value(values, "owner", package.target)
    add_value(values, "source", package.source)
    add_value(values, "output", package.bo)
    add_value(values, "toolchain", tools.identity())
    add_value(values, "execution-toolchain", tools.execution_identity(target))
    add_value(values, "option-groups", util.option_groups_identity(graph.effective_option_groups))
    add_value(values, "program", program)
    for index, argument in ipairs(args or {}) do
        add_value(values, string.format("argv[%d]", index), argument)
    end
    for _, source in ipairs(dictionary_keys(package.sources)) do
        add_value(values, "declared-source", source)
    end
    for _, input in ipairs(dictionary_keys(package.inputs)) do
        add_value(values, "scanner-input", input)
    end
    for _, depname in ipairs(dictionary_keys(package.deps)) do
        local dep_package = graph.packages and graph.packages[depname]
        local provider = graph.providers and graph.providers[depname]
        add_value(values, "dependency", depname)
        if provider and provider.bo then
            -- Bluetcl may report the exported source-side pseudo .bo during a
            -- clean scan and the compiled provider .bo on later scans.  Both
            -- describe the same edge; canonicalize it to the artifact that
            -- the package compile job actually consumes.
            add_value(values, "dependency-scan-path", provider.bo)
            add_value(values, "dependency-kind", "provider")
            add_value(values, "dependency-target", provider.target)
            add_value(values, "dependency-target-name", provider.target_name)
            add_value(values, "dependency-output-dir", provider.output_dir)
            add_value(values, "dependency-bo", provider.bo)
            add_value(values, "dependency-source", provider.source)
        elseif dep_package and dep_package.bo then
            add_value(values, "dependency-scan-path", package.dep_paths and package.dep_paths[depname])
            add_value(values, "dependency-kind", "owned")
            add_value(values, "dependency-target", dep_package.target)
            add_value(values, "dependency-bo", dep_package.bo)
            add_value(values, "dependency-source", dep_package.source)
        elseif graph.builtin and graph.builtin[depname] then
            add_value(values, "dependency-scan-path", package.dep_paths and package.dep_paths[depname])
            add_value(values, "dependency-kind", "builtin")
        else
            add_value(values, "dependency-scan-path", package.dep_paths and package.dep_paths[depname])
            add_value(values, "dependency-kind", "source-only")
            add_value(values, "dependency-source", dep_package and dep_package.source)
        end
    end
    return values
end

local function provider_job(jobgraph, provider, package_name)
    if not provider or not provider.target then
        return nil
    end
    return provider.target .. "/bluespec/" .. (provider.flavor and provider.flavor .. "/" or "")
        .. "package/" .. package_name
end

local function add_order(jobgraph, before, after)
    if jobgraph:has(before) and jobgraph:has(after) then
        jobgraph:add_orders(before, after)
    else
        pending_orders[before] = pending_orders[before] or {}
        table.insert(pending_orders[before], after)
    end
end

local function flush_orders(jobgraph, job)
    local pending = pending_orders[job]
    if pending then
        for _, after in ipairs(pending) do
            if jobgraph:has(after) then
                jobgraph:add_orders(job, after)
            end
        end
        pending_orders[job] = nil
    end
end

local function schedule_packages(target, jobgraph, graph)
    local jobs = {}
    for _, provider in pairs(graph.provider_views or {}) do
        for _, job in pairs(schedule_packages(provider.target, jobgraph, provider.graph)) do
            jobs[job] = job
        end
    end
    local names = package_names(graph)
    for _, name in ipairs(names) do
        local package = graph.packages[name]
        if package.source then
            -- Every package directory is visible in the flavor's -p, including
            -- siblings that compile later. Prepare them before any jobs run.
            os.mkdir(package.output_dir or graph.output_dir)
            local job = package_job(target, name, graph.flavor)
            jobs[name] = job
            if not jobgraph:has(job) then
                jobgraph:add(job, function(index, total, opt)
                    local inputs = {}
                    for source in pairs(package.sources or {}) do
                        table.insert(inputs, source)
                    end
                    for input in pairs(package.inputs or {}) do
                        table.insert(inputs, input)
                    end
                    for depname in pairs(package.deps or {}) do
                        local dep_package = graph.packages[depname]
                        local provider = graph.providers and graph.providers[depname]
                        if dep_package and dep_package.bo then
                            table.insert(inputs, dep_package.bo)
                        elseif provider and provider.bo then
                            table.insert(inputs, provider.bo)
                        end
                    end
                    inputs = util.unique_sorted(inputs)
                    local program, args = tools.package_args(target, graph, package, nil)
                    local values = package_depend_values(target, graph, name, package, program, args)
                    depend.on_changed(function()
                        if opt and opt.progress then
                            progress.show(opt.progress, "compiling Bluespec package %s", name)
                        end
                        -- Keep the search directory continuously present while
                        -- other BSC processes use it; only this job owns its contents.
                        if graph.flavor then os.rm(path.join(package.output_dir, "*")) end
                        os.mkdir(package.output_dir or graph.output_dir)
                        if graph.flavor then
                            os.mkdir(package.info_dir)
                            if graph.flavor == "verilog" then os.mkdir(package.rtl_dir) end
                        end
                        util.invalidate_artifact(package.bo)
                        local function compile()
                            tools.run_bsc(target, args, {graph = graph, job = job,
                                phase = graph.flavor and "package-" .. graph.flavor or "package"})
                        end
                        if graph.flavor then resources.with_backend(compile) else compile() end
                        complete_package(package)
                        return {}
                    end, {
                        dependfile = target:dependfile(package.bo),
                        files = inputs,
                        values = values,
                        changed = target:is_rebuilt() or not package_ready(package),
                    })
                end)
            end
            flush_orders(jobgraph, job)
        end
    end

    for _, name in ipairs(names) do
        local package = graph.packages[name]
        local job = jobs[name]
        if job then
            for dep in pairs(package.deps or {}) do
                local depjob = jobs[dep]
                if not depjob then
                    depjob = provider_job(jobgraph, graph.providers and graph.providers[dep], dep)
                end
                if depjob then
                    add_order(jobgraph, depjob, job)
                end
            end
        end
    end
    target:data_set("bluespec.package_jobs", jobs)
    return jobs
end

local function append_pairs(args, pairs)
    for _, pair in ipairs(pairs or {}) do
        for _, value in ipairs(pair) do
            table.insert(args, value)
        end
    end
end

local function backend_args(target, graph, backend, phase)
    local program, args = tools.package_args(target, graph, nil, backend)
    if backend == "bluesim" then
        table.insert(args, "-simdir")
        table.insert(args, util.simdir(target))
    elseif backend == "verilog" then
        table.insert(args, "-vdir")
        table.insert(args, util.verilog_dir(target))
    elseif backend == "systemc" then
        table.insert(args, "-simdir")
        table.insert(args, util.backend_dir(target, "systemc"))
    end
    if phase == "generate" then
        if backend == "systemc" then
            table.insert(args, "-e")
            table.insert(args, assert(graph.top, "Bluespec backend requires a top module"))
        else
            table.insert(args, "-elab")
            table.insert(args, "-g")
            table.insert(args, assert(graph.top, "Bluespec backend requires a top module"))
            table.insert(args, graph.root)
        end
    elseif phase == "link" then
        table.insert(args, "-e")
        table.insert(args, assert(graph.top, "Bluespec backend requires a top module"))
        table.insert(args, "-o")
        table.insert(args, path.absolute(target:targetfile()))
        append_pairs(args, native.link_args(target))
        for _, option in ipairs(graph.effective_link_options or {}) do
            table.insert(args, "-Xl")
            table.insert(args, option)
        end
    end
    return program, args
end

local function generated_sources(directory)
    local result = {}
    for _, pattern in ipairs({"*.c", "*.cc", "*.cpp", "*.cxx"}) do
        for _, source in ipairs(os.files(path.join(directory, pattern))) do
            table.insert(result, source)
        end
        for _, source in ipairs(os.files(path.join(directory, "**", pattern))) do
            table.insert(result, source)
        end
    end
    local unique = {}
    local ordered = {}
    for _, source in ipairs(result) do
        if not unique[source] then
            unique[source] = true
            table.insert(ordered, source)
        end
    end
    table.sort(ordered)
    return ordered
end

local function systemc_elaboration_args(target, graph)
    local program, args = tools.package_args(target, graph, nil, "bluesim")
    table.insert(args, "-simdir")
    table.insert(args, util.backend_dir(target, "systemc"))
    table.insert(args, "-elab")
    table.insert(args, "-g")
    table.insert(args, assert(graph.top, "Bluespec backend requires a top module"))
    table.insert(args, graph.root)
    return program, args
end

local function systemc_prefix(target)
    return "bsc_" .. tostring(hash.strhash64(target:fullname()))
end

-- Different models can contain different implementations of the same BSV
-- module. Static archives otherwise silently share MOD_<module> constructors.
-- Only internal C++ identifiers are scoped; public tops and BSV/RTL stay put.
local function systemc_isolation(target, graph)
    local modules = {}
    local directories = table.join({graph.output_dir}, graph.package_dirs or {})
    for _, directory in ipairs(util.unique_sorted(directories)) do
        for _, artifact in ipairs(os.files(path.join(directory, "*.ba"))) do
            local name = path.filename(artifact):sub(1, -4)
            if name ~= graph.top then modules[name] = true end
        end
    end
    local prefix = systemc_prefix(target)
    local defines, identifiers = {}, {}
    for _, name in ipairs(dictionary_keys(modules)) do
        local original = "MOD_" .. name
        local isolated = "MOD_" .. prefix .. "_" .. name
        table.insert(defines, original .. "=" .. isolated)
        identifiers[original] = isolated
        identifiers["__" .. name .. "_h__"] = prefix .. "_" .. name .. "_h"
    end
    return defines, identifiers
end

local function systemc_generate_args(target, graph, defines)
    local program, args = backend_args(target, graph, "systemc", "generate")
    table.insert(args, "-o")
    table.insert(args, path.join(util.backend_dir(target, "systemc"), ".bsc-systemc-model"))
    for _, define in ipairs(defines or {}) do
        table.insert(args, "-Xc++")
        table.insert(args, "-D" .. define)
    end
    append_pairs(args, native.systemc_args(target))
    return program, args
end

local function build_systemc(target, graph)
    local systemc_dir = util.backend_dir(target, "systemc")
    os.rm(systemc_dir)
    os.mkdir(systemc_dir)
    local include_dir = path.join(systemc_dir, "include")
    os.mkdir(include_dir)
    -- SystemC elaboration consumes the Bluesim .ba/object closure first;
    -- the SystemC link step then emits the native C/C++ model sources.
    local _, elaboration_args = systemc_elaboration_args(target, graph)
    tools.run_bsc(target, elaboration_args, {
        graph = graph,
        job = backend_job(target, "systemc"),
        phase = "systemc-elaborate",
    })
    local defines, identifiers = systemc_isolation(target, graph)
    local program, args = systemc_generate_args(target, graph, defines)
    local bsc_output = path.join(util.backend_dir(target, "systemc"), ".bsc-systemc-model")
    tools.run_bsc(target, args, {
        graph = graph,
        job = backend_job(target, "systemc"),
        phase = "systemc-generate",
    })
    local headers = {}
    for _, pattern in ipairs({"*.h", "*.hh", "*.hpp", "*.hxx"}) do
        for _, header in ipairs(os.files(path.join(systemc_dir, pattern))) do
            table.insert(headers, header)
        end
        for _, header in ipairs(os.files(path.join(systemc_dir, "**", pattern))) do
            if path.normalize(header) ~= path.normalize(include_dir) and
                not (path.normalize(header):sub(1, #path.normalize(include_dir) + 1) ==
                    path.normalize(include_dir) .. "/") then
                table.insert(headers, header)
            end
        end
    end
    for _, header in ipairs(headers) do
        local relative = path.relative(header, systemc_dir)
        local destination = path.join(include_dir, relative)
        os.mkdir(path.directory(destination))
        -- Public headers from multiple models may appear in one translation
        -- unit. Rename complete identifiers and guards, not substrings.
        local contents = assert(io.readfile(header))
        contents = contents:gsub("%f[%w_][%a_][%w_]*%f[^%w_]", identifiers)
        io.writefile(destination, contents)
    end
    local sources = generated_sources(util.backend_dir(target, "systemc"))
    if #sources == 0 then
        raise("BSC SystemC backend produced no C/C++ sources for target(%s)", target:name())
    end
    local objects = {}
    for _, source in ipairs(sources) do
        local object = target:objectfile(source)
        os.mkdir(path.directory(object))
        local includedirs = {
            include_dir,
            path.join(tools.tools().bluespecdir, "Bluesim"),
        }
        for _, directory in ipairs(native.include_dirs(target)) do
            table.insert(includedirs, directory)
        end
        local configs = {
            includedirs = includedirs,
            sysincludedirs = native.sysinclude_dirs(target),
            -- BSC's objects are discarded below. Its generated sources must
            -- receive the same preprocessor renames when Xmake compiles them.
            defines = defines,
        }
        compiler.compile(source, object, {target = target, configs = configs})
        table.insert(objects, object)
    end
    linker.link("static", "cxx", objects, path.absolute(target:targetfile()), {target = target})
    os.rm(bsc_output)
end

local function build_verilog(target, graph)
    local filelist = util.verilog_filelist(target)
    os.rm(filelist)
    local rtl_dir = util.verilog_dir(target)
    os.rm(rtl_dir)
    os.mkdir(rtl_dir)
    local program, args = backend_args(target, graph, "verilog", "generate")
    tools.run_bsc(target, args, {
        graph = graph,
        job = backend_job(target, "verilog"),
        phase = "verilog-generate",
    })
    -- Library variants own their synthesized modules. Materialize the needed
    -- closure into the consumer's public directory so its filelist remains
    -- self-contained, including after a synthesized module disappears.
    local directories = {}
    local visited = {}
    local root_provider = graph.providers[graph.root_name]
    local root_owner = root_provider and root_provider.target or graph.target
    local function collect(current, name)
        local key = current.target .. "/" .. name
        if visited[key] then return end
        visited[key] = true
        local provider = current.providers[name]
        if provider then
            return collect(current.provider_views[provider.target].graph, name)
        end
        local package = current.packages[name]
        if not package then return end -- BSC builtin package
        -- The endpoint just emitted its root compilation unit, even when that
        -- source belongs to a provider. Use the endpoint's configuration.
        if package.rtl_dir and (current.target ~= root_owner or name ~= graph.root_name) then
            table.insert(directories, package.rtl_dir)
        end
        -- A warm Bluetcl scan may contain only a provider .bo edge, with no
        -- source record or transitive imports. Follow its owner's graph to
        -- recover the synthesized closure without adding source search paths.
        for dep in pairs(package.deps or {}) do collect(current, dep) end
    end
    collect(graph, graph.root_name)
    for _, directory in ipairs(util.unique_sorted(directories)) do
        for _, source in ipairs(os.files(path.join(directory, "*.v"))) do
            local destination = path.join(rtl_dir, path.filename(source))
            if os.isfile(destination) then
                if io.readfile(destination) ~= io.readfile(source) then
                    raise("conflicting synthesized Verilog module %s for target(%s)",
                        path.filename(source), target:name())
                end
            else
                os.cp(source, destination)
            end
        end
    end
    local files = os.files(path.join(rtl_dir, "*.v"))
    table.sort(files)
    if #files == 0 then
        raise("BSC Verilog backend produced no Verilog files for target(%s)", target:name())
    end
    local lines = {}
    for _, file in ipairs(files) do
        table.insert(lines, file)
    end
    os.mkdir(path.directory(filelist))
    io.writefile(filelist, table.concat(lines, "\n") .. "\n")
end

local function build_bluesim(target, graph)
    local sim_dir = util.simdir(target)
    os.rm(sim_dir)
    os.mkdir(sim_dir)
    local program, args = backend_args(target, graph, "bluesim", "generate")
    tools.run_bsc(target, args, {
        graph = graph,
        job = backend_job(target, "bluesim"),
        phase = "bluesim-generate",
    })
    local link_program, link_args = backend_args(target, graph, "bluesim", "link")
    os.mkdir(path.directory(path.absolute(target:targetfile())))
    tools.run_bsc(target, link_args, {
        graph = graph,
        job = backend_job(target, "bluesim"),
        phase = "bluesim-link",
    })
end

local function reset_elaboration_artifacts(graph)
    -- BSC's update check for .ba files does not include the full command-line
    -- configuration. A package .bo can therefore be rebuilt for changed
    -- defines/options while `-g` silently reuses an older top elaboration.
    -- This whole directory belongs to the endpoint; shared package variants
    -- are immutable during top elaboration, including provided-root endpoints.
    os.rm(graph.output_dir)
    os.mkdir(graph.output_dir)
    os.mkdir(graph.info_dir)
end

local function backend_inputs(target, graph)
    local files = {}
    -- Top compilation consumes its source and textual includes directly,
    -- including when a library also provides this source under other flags.
    table.insert(files, graph.root)
    local root = graph.packages[graph.root_name]
    for source in pairs(root and root.sources or {}) do table.insert(files, source) end
    for input in pairs(root and root.inputs or {}) do table.insert(files, input) end
    for _, package in pairs(graph.packages or {}) do
        if package.bo then
            table.insert(files, package.bo)
        end
        if package.manifest then table.insert(files, package.manifest) end
    end
    for _, provider in pairs(graph.providers or {}) do
        if provider.bo then
            table.insert(files, provider.bo)
        end
        if provider.manifest then table.insert(files, provider.manifest) end
    end
    -- Native BDPI/static dependencies are ordinary Xmake targets.  Their
    -- archives must participate in the backend dependfile just like `.bo`
    -- providers do.
    for _, targetfile in ipairs(native.targetfiles(target)) do
        table.insert(files, targetfile)
    end
    return util.unique_sorted(files)
end

local function backend_ready(target, graph, backend)
    if backend == "bluesim" then
        local output = path.absolute(target:targetfile())
        return os.isfile(output) and os.isfile(output .. ".so")
    elseif backend == "verilog" then
        local filelist = util.verilog_filelist(target)
        if not os.isfile(filelist) then return false end
        local count = 0
        for file in (io.readfile(filelist) or ""):gmatch("[^\r\n]+") do
            if not os.isfile(file) then return false end
            count = count + 1
        end
        return count > 0
    elseif backend == "systemc" then
        local include_dir = path.join(util.backend_dir(target, "systemc"), "include")
        local headers = os.files(path.join(include_dir, "*.h"))
        for _, pattern in ipairs({"*.hh", "*.hpp", "*.hxx"}) do
            for _, header in ipairs(os.files(path.join(include_dir, pattern))) do
                table.insert(headers, header)
            end
        end
        for _, pattern in ipairs({"*.h", "*.hh", "*.hpp", "*.hxx"}) do
            for _, header in ipairs(os.files(path.join(include_dir, "**", pattern))) do
                table.insert(headers, header)
            end
        end
        return os.isfile(path.absolute(target:targetfile())) and
            #headers > 0
    end
    return true
end

local function backend_depend(target, graph, backend, callback)
    local marker
    if backend == "verilog" then
        marker = util.verilog_filelist(target)
    else
        marker = path.absolute(target:targetfile())
    end
    local values = {
        "bluespec-backend-depend-v4",
        backend,
        graph.fingerprint,
        graph.top or "",
        tools.identity(),
        tools.execution_identity(target),
        table.concat(graph.effective_link_options or {}, "\n"),
        table.concat(util.list(target:get("links")), "\n"),
        table.concat(util.list(target:get("linkdirs")), "\n"),
        table.concat(util.list(target:get("syslinks")), "\n"),
        native.link_identity(target),
        backend == "systemc" and native.systemc_identity(target) or "",
    }
    if backend == "systemc" then
        add_value(values, "systemc-isolation", systemc_isolation_contract)
        add_value(values, "systemc-prefix", systemc_prefix(target))
        -- The internal module set is derived after top elaboration, from the
        -- tracked package closure. Do not fingerprint temporary .ba presence:
        -- that would make clean and warm signatures differ unnecessarily.
        for phase, command in ipairs({
            {systemc_elaboration_args(target, graph)},
            {systemc_generate_args(target, graph)},
        }) do
            add_value(values, string.format("systemc-program[%d]", phase), command[1])
            for index, argument in ipairs(command[2] or {}) do
                add_value(values, string.format("systemc-argv[%d][%d]", phase, index), argument)
            end
        end
    end
    local completion = path.join(util.state_dir(target), backend .. ".complete")
    local signature = tostring(hash.strhash64(table.concat(values, "\n")))
    local completed_signature = os.isfile(completion) and
        (io.readfile(completion) or ""):gsub("[\r\n]+$", "") or ""
    depend.on_changed(function()
        return resources.with_backend(function()
            -- Do not invalidate completion or target-private elaboration state
            -- until this backend owns the project-wide resource slot.
            os.rm(completion)
            local result = callback()
            io.writefile(completion, signature .. "\n")
            return result
        end)
    end, {
        dependfile = target:dependfile(marker),
        files = backend_inputs(target, graph),
        values = values,
        changed = target:is_rebuilt() or not backend_ready(target, graph, backend) or
            completed_signature ~= signature,
    })
end

local function schedule_backend(target, jobgraph, graph, backend, package_jobs)
    local job = backend_job(target, backend)
    if not jobgraph:has(job) then
        jobgraph:add(job, function(index, total, opt)
            local function show_progress()
                if opt and opt.progress then
                    progress.show(opt.progress, "building Bluespec %s %s", backend, target:name())
                end
            end
            if backend == "bluesim" then
                backend_depend(target, graph, backend, function()
                    show_progress()
                    reset_elaboration_artifacts(graph)
                    build_bluesim(target, graph)
                    return {}
                end)
            elseif backend == "verilog" then
                backend_depend(target, graph, backend, function()
                    show_progress()
                    reset_elaboration_artifacts(graph)
                    build_verilog(target, graph)
                    return {}
                end)
            elseif backend == "systemc" then
                backend_depend(target, graph, backend, function()
                    show_progress()
                    reset_elaboration_artifacts(graph)
                    build_systemc(target, graph)
                    return {}
                end)
            end
        end)
    end
    for _, package_job_name in pairs(package_jobs) do
        if jobgraph:has(package_job_name) then
            add_order(jobgraph, package_job_name, job)
        end
    end
    target:data_set("bluespec.backend_job", job)
end

function schedule_build(target, jobgraph, backend)
    cache.flush()
    local graph = graphmod.get(target)
    if not graph then
        raise("target(%s) has no Bluespec graph; prepare phase did not run", target:name())
    end
    if backend == "bluesim" or backend == "verilog" or backend == "systemc" then
        graph = package_view(target, graph, backend == "verilog" and "verilog" or "sim")
        local package_jobs = schedule_packages(target, jobgraph, graph)
        schedule_backend(target, jobgraph, graph, backend, package_jobs)
    elseif backend ~= "bluespec.library" or needs_neutral(target, jobgraph) then
        schedule_packages(target, jobgraph, graph)
    end
end
