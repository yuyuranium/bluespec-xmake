-- Real BSC: cold package search paths must be usable and must not repeat -bdir.
function main()
    local root = path.absolute(path.join(os.scriptdir(), ".."))
    local work = os.tmpfile() .. "-search-paths"
    os.mkdir(work)
    local tools = import("bluespec.tools", {rootdir = path.join(root, "modules")})
    local outdir, provider_dir = path.join(work, "output"), path.join(work, "provider")
    local graph = {
        output_dir = outdir, info_dir = path.join(work, "info"),
        search_dirs = {outdir, path.relative(outdir), provider_dir, path.relative(provider_dir)},
        providers = {Provider = {output_dir = provider_dir}},
    }
    local _, before = tools.package_args({}, graph)
    local search
    for index, argument in ipairs(before) do
        if argument == "-p" then search = before[index + 1] end
    end
    assert(not search:find(outdir, 1, true), "normalized -bdir repeated in -p")
    local occurrences = 0
    for _, directory in ipairs(path.splitenv(search)) do
        if directory == provider_dir then occurrences = occurrences + 1 end
    end
    assert(occurrences == 1, "provider path was removed or not normalized/deduplicated")
    os.mkdir(provider_dir)
    local _, after = tools.package_args({}, graph)
    assert(table.concat(before, "\n") == table.concat(after, "\n"),
        "compile argv depends on whether provider outputs already exist")
    os.cp(path.join(root, "tests/cases/package_demand"), work)
    local project = path.join(work, "package_demand")
    -- Sibling package jobs share a search path before either output exists.
    local leaf = path.join(project, "leaf/Leaf.bsv")
    io.writefile(leaf, (assert(io.readfile(leaf)):gsub("package Leaf;",
        "package Leaf;\nimport Left::*;\nimport Right::*;")))
    for _, name in ipairs({"Left", "Right"}) do
        io.writefile(path.join(project, "leaf", name .. ".bsv"), "package " .. name .. "; endpackage\n")
    end
    local sequence = 0
    local function run(arguments)
        sequence = sequence + 1
        local stdout, stderr = path.join(work, sequence .. ".out"), path.join(work, sequence .. ".err")
        local command = {arguments[1], "-P", project}
        if arguments[1] == "build" then table.insert(command, "-v") end
        for index = 2, #arguments do table.insert(command, arguments[index]) end
        local code = os.execv(os.programfile(), command, {
            curdir = project, envs = {BLUESPEC_XMAKE_ROOT = root},
            stdout = stdout, stderr = stderr, try = true,
        })
        local output = (io.readfile(stdout) or "") .. (io.readfile(stderr) or "")
        assert(code == 0, "search path build failed; logs in " .. work .. "\n" .. output)
        assert(not output:find("S0073", 1, true) and not output:find("S0091", 1, true),
            "duplicate or missing BSC search directory; logs in " .. work .. "\n" .. output)
        return output
    end
    local function configure(directory)
        run({"config", "-c", "-y", "-o", directory,
            -- Flavor packages use the elaboration pool too. Allow two sibling
            -- compiles; each build below has only one endpoint backend.
            "--bluespec_backend_jobs=2", "--bluespec_bsc_jobs=2", "--bluespec_scan_jobs=2"})
    end
    local function quiet(target)
        local output = run({"build", "-j2", target})
        for _, message in ipairs({"scanning Bluespec", "compiling Bluespec", "building Bluespec"}) do
            assert(not output:find(message, 1, true), "unchanged build: " .. output)
        end
    end
    -- Separate empty trees exercise both backend variants and neutral packages.
    for _, target in ipairs({"rtl", "sim_a", "lib_a"}) do
        configure("build-" .. target)
        run({"build", "-j2", target})
        quiet(target)
        run({"build", "-r", "-j2", target})
        quiet(target)
    end
    configure("build-sim_a")
    quiet("sim_a")
    assert(run({"run", "sim_a"}):find("VALUE=7", 1, true), "lost transitive provider behavior")
    os.sleep(1100)
    io.writefile(leaf, assert(io.readfile(leaf)) .. "\n// incremental search path check\n")
    local changed = run({"build", "-j2", "sim_a"})
    assert(changed:find("compiling Bluespec package Leaf", 1, true), "leaf was not rebuilt")
    assert(changed:find("compiling Bluespec package Lib", 1, true), "reverse dependency was not rebuilt")
    assert(run({"run", "sim_a"}):find("VALUE=7", 1, true), "incremental provider behavior changed")
    quiet("sim_a")
    os.rm(work)
    print("Bluespec cold/warm search path checks passed")
end
