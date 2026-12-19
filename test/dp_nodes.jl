@testset "Shared DP grids and portable run snapshots" begin
    presets = joinpath(@__DIR__, "..", "configs")
    nodes = TOML.parsefile(joinpath(presets,"dp_nodes.toml"))
    for filename in ("baseline.toml","single_pair.toml","retention.toml")
        file = joinpath(presets, filename)
        raw = TOML.parsefile(file)
        copy_before = deepcopy(raw)
        cfg = load_config(file)
        @test load_config(raw).arbitrageur == cfg.arbitrageur
        @test raw == copy_before
        for (name, value) in nodes["dealer"]["model"]
            @test all(d -> getproperty(d.model, Symbol(name)) == value, cfg.dealers)
        end
        for (name, value) in nodes["arbitrageur"]
            @test getproperty(cfg.arbitrageur, Symbol(name)) == value
        end
        @test !haskey(F.resolved_settings(cfg,raw),"dp_nodes_file")
    end

    mktempdir() do dir
        save(path, data) = write(path, sprint(io -> TOML.print(io,data;sorted=true)))
        src = TOML.parsefile(joinpath(presets,"baseline.toml"))
        src["dp_nodes_file"] = joinpath("grid","custom.toml")
        file = joinpath(dir,"market.toml")
        save(file,src)
        @test_throws ArgumentError load_config(file)
        gridfile = joinpath(mkpath(joinpath(dir,"grid")),"custom.toml")
        nodes["dealer"]["model"]["quote_nodes"] = 13
        nodes["arbitrageur"]["spread_nodes"] = 19
        save(gridfile,nodes)
        @test load_config(file).dealers[1].model.quote_nodes == 13
        @test load_config(file).arbitrageur.spread_nodes == 19
        active,inactive = experiment_settings(read(file,String);config_dir=dir)
        settings = F.read_settings(file)
        @test !haskey(settings,"dp_nodes_file")
        @test TOML.parse(active.text) == settings
        @test !inactive.config.arbitrageur.enabled
        # An inline experiment may change one coordinate without mutating the grid file.
        src["dealer"]["model"]["quote_nodes"] = 15
        save(file,src)
        @test load_config(file).dealers[1].model.quote_nodes == 15
        @test load_config(file).arbitrageur.spread_nodes == 19
        @test TOML.parsefile(gridfile) == nodes
        settings["arbitrageur"]["spread_nodes"] = 21
        @test load_config(settings).arbitrageur.spread_nodes == 21

        nodes["arbitrageur"]["spread_nodes"] = 1
        save(gridfile,nodes)
        @test_throws ArgumentError load_config(file)
        nodes["arbitrageur"]["spread_nodes"] = 23
        nodes["arbitrageur"]["spread_node"] = 17
        save(gridfile,nodes)
        @test_throws ArgumentError load_config(file)

        # The archived texts remain usable even if the live node file is now invalid.
        for arm in (active,inactive)
            snapshot = TOML.parse(arm.text)
            @test !haskey(snapshot,"dp_nodes_file")
            @test load_config(snapshot).dealers[1].model.quote_nodes == 13
            @test load_config(snapshot).arbitrageur.spread_nodes == 19
        end
    end
end
