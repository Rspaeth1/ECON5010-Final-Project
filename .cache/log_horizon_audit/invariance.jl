# Load the saved implementation independently; do not reconstruct its expected behavior with the new adapter.
include(joinpath(@__DIR__, "..", "log_horizon_validation", "compare_before.jl"))
# Strategy settings also contain ordinary tuples, whose field names are integer positions.
plain_snapshot(value::Tuple) = map(plain_snapshot, value)
using SHA
module BeforeUnits
    include(joinpath(@__DIR__, "..", "log_horizon_validation", "before", "src", "main", "FinalProject.jl"))
end
const Original = BeforeUnits.FinalProject
const Current = Main.FinalProject
const before_root = joinpath(@__DIR__, "..", "log_horizon_validation", "before")

function load_original(settings)
    return mktemp() do file, io
        TOML.print(io, settings)
        close(io)
        Original.load_config(file)
    end
end

# Agent-visible settings and information must match the original interface for every policy group.
function policy_views(mod, config, path, draws)
    agents = mod.baseline_agents(config)
    market = mod.initialize_market(config, agents.agents)
    books = [mod.OrderBook(asset) for asset in eachindex(config.dealers)]
    context = mod.TradingContext(market, config, path, draws, books, 0)
    return [(settings = plain_snapshot(mod.agent_settings(agent, config)),
             information = plain_snapshot(mod.agent_information(agent, context))) for agent in agents.agents]
end

function compare_implementations(old_config, new_config, description)
    old_draws = Original.draw_primitives(Xoshiro(old_config.seed), old_config)
    new_draws = Current.draw_primitives(Xoshiro(new_config.seed), new_config)
    @test isequal(plain_snapshot(old_draws), plain_snapshot(new_draws))
    old_path = Original.reference_path(old_config, old_draws; retain_trace = true)
    new_path = Current.reference_path(new_config, new_draws; retain_trace = true)
    @test isequal(plain_snapshot(old_path), plain_snapshot(new_path))
    old_run = Original.simulate(old_config, old_path, old_draws)
    new_run = Current.simulate(new_config, new_path, new_draws)
    @test isequal(plain_snapshot(old_run), plain_snapshot(new_run))
    @test isequal(policy_views(Original, old_config, old_path, old_draws), policy_views(Current, new_config, new_path, new_draws))
    println(description, ": ", old_config.periods, " ticks, ", length(old_run.fills), " fills; draws, full trace, trading records and policy inputs identical")
end

@testset "Independent original implementation and source boundaries" begin
    files = vcat([joinpath("src", directory, name) for directory in ("price_series_generation", "agents", "virtual_exchange")
        for name in readdir(joinpath(pwd(), "src", directory))],
        ["src/main/simulation.jl", "src/main/reporting.jl", "final_project.jl", "Project.toml", "Manifest.toml"])
    for file in files
        @test sha256(read(joinpath(before_root, file))) == sha256(read(joinpath(pwd(), file)))
    end
    for file in ("baseline.toml", "single_pair.toml", "retention.toml")
        old_config = Original.load_config(joinpath(before_root, "configs", file))
        new_config = Current.load_config(joinpath(pwd(), "configs", file))
        for name in fieldnames(typeof(old_config))
            @test isequal(plain_snapshot(getfield(old_config, name)), plain_snapshot(getfield(new_config, name)))
        end
        compare_implementations(old_config, new_config, file)
    end
    for scenario in (:depth_and_latency, :funded_accounts, :lookahead_and_explicit_v0)
        source = TOML.parsefile(joinpath(before_root, "configs", "baseline.toml"))
        source["run"]["periods"] = 32
        source["run"]["seed"] = 37
        if scenario === :depth_and_latency
            source["book"]["depth"] = 3
            source["latency"]["mode"] = "random"
        elseif scenario === :funded_accounts
            source["margin"]["unlimited"] = false
            source["margin"]["bankrolls"] = Dict(string(group, "_", asset) => 10000.0
                for group in ("dealer", "liquidity") for asset in 1:4)
            source["margin"]["bankrolls"]["informed"] = 10000.0
        else
            source["flow"]["informed_lookahead"] = 4
            source["fundamentals"]["factors"][1]["drift"] = 1 / 4096
            source["fundamentals"]["factors"][1]["initial_variance"] = 1 / 32768
        end
        compare_implementations(load_original(source), Current.load_config(Current.rebase_settings(source, 525600.0)), string(scenario))
    end
end

@testset "Annual/daily source re-expression and independent reporting horizons" begin
    source = TOML.parsefile(joinpath(pwd(), "configs", "baseline.toml"))
    source["run"]["periods"] = 64
    base = Current.load_config(source)
    draws = Current.draw_primitives(Xoshiro(base.seed), base)
    path = Current.reference_path(base, draws; retain_trace = true)
    run = Current.simulate(base, path, draws)
    for H in (1.0, 1440.0, 2.5, 31536000.0)
        rebased = Current.load_config(Current.rebase_settings(source, H))
        next_draws = Current.draw_primitives(Xoshiro(rebased.seed), rebased)
        next_path = Current.reference_path(rebased, next_draws; retain_trace = true)
        next_run = Current.simulate(rebased, next_path, next_draws)
        # Re-expression can move lambda by one ulp and therefore move exact event/mesh times.
        # The stream identities, marks and standardized normal draws must still agree.
        for field in (:seed, :latency_seed, :retention_marks, :liquidity_arrivals, :liquidity_directions,
                      :liquidity_sizes, :liquidity_price_draws)
            @test isequal(getfield(draws, field), getfield(next_draws, field))
        end
        @test length(draws.events) == length(next_draws.events)
        for (old, new) in zip(draws.events, next_draws.events)
            @test (old.id, old.sign, old.magnitude, old.mark) == (new.id, new.sign, new.magnitude, new.mark)
            @test abs(old.time - new.time) <= 8eps(Float64(base.periods))
        end
        @test size(draws.mesh) == size(next_draws.mesh)
        @test maximum(abs, draws.mesh - next_draws.mesh) <= 8eps(Float64(base.periods))
        for field in (:factor_return_increments, :factor_variance_increments, :residual_increments)
            old_normals = getfield(draws, field) ./ sqrt.(diff(draws.mesh))'
            new_normals = getfield(next_draws, field) ./ sqrt.(diff(next_draws.mesh))'
            @test new_normals ≈ old_normals rtol = 4eps(Float64) atol = 4eps(Float64)
        end
        @test next_path.reference_prices ≈ path.reference_prices rtol = 4e-15 atol = 1e-12
        # Hold primitives fixed to isolate coefficient roundoff from a moved event mesh.
        coupled = Current.reference_path(rebased, draws; retain_trace = true)
        @test coupled.trace.factor_variances ≈ path.trace.factor_variances rtol = 4e-15 atol = 1e-18
        @test coupled.reference_prices ≈ path.reference_prices rtol = 4e-15 atol = 1e-12
        @test isequal(plain_snapshot(run), plain_snapshot(next_run))
        println("Source horizon ", H, ": max price difference ", maximum(abs, next_path.reference_prices - path.reference_prices), "; trading records identical")
    end
    for reporting in (1440.0, 2.5, 1.0), seconds in (1.0, 60.0)
        settings = deepcopy(source)
        settings["time"]["reporting_horizon_ticks"] = reporting
        settings["time"]["tick_duration_seconds"] = seconds
        config = Current.load_config(settings)
        next_draws = Current.draw_primitives(Xoshiro(config.seed), config)
        next_path = Current.reference_path(config, next_draws; retain_trace = true)
        @test isequal(plain_snapshot(draws), plain_snapshot(next_draws))
        @test isequal(plain_snapshot(path), plain_snapshot(next_path))
        @test isequal(plain_snapshot(run), plain_snapshot(Current.simulate(config, next_path, next_draws)))
    end
end

@testset "Normalized source-horizon variance equation" begin
    source = TOML.parsefile(joinpath(pwd(), "configs", "baseline.toml"))
    for H in (1.0, 2.5, 1440.0, 525600.0)
        settings = Current.rebase_settings(source, H)
        config = Current.load_config(settings)
        channel = config.fundamentals.factors[1].variance
        factor = settings["fundamentals"]["factors"][1]
        anchor, u, C, B, Q = channel.initial_variance, 0.37, 0.012, -0.7, 0.0005
        h, V, B_H = 1 / H, H * anchor, B / sqrt(H)
        horizon_variance = (1 - u) * V + u * (factor["omega"] + factor["beta"] * V) +
            factor["alpha"] * C^2 / h + factor["eta"] * Q / h + factor["zeta"] * B_H^2 / h
        @test horizon_variance ≈ H * Current.channel_variance(channel, anchor, u, C, B, Q) rtol = 2e-15
    end
end
