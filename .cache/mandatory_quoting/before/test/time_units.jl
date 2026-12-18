# Unit comparisons deliberately omit provenance display metadata and private continuation objects.
function unit_snapshot(value::FinalProject.DGPProvenance)
    return (identity = value.identity, seed = value.root_seed, forced_events = value.forced_events,
        forced_retention = value.forced_retention, controlled = value.controlled)
end
function unit_snapshot(value::FinalProject.SimulationResult)
    return (quotes = value.closing_quotes, indications = value.indicative_midpoints, inventory = value.dealer_inventory,
        venue = value.venue_cash, fills = unit_snapshot(value.fills), accounts = unit_snapshot(value.accounts),
        orders = unit_snapshot(value.terminal_orders), policies = unit_snapshot(value.policies))
end
unit_snapshot(value::Tuple) = map(unit_snapshot, value)
unit_snapshot(value::FinalProject.Dealer) = (id=value.id,asset=value.asset,spec=unit_snapshot(value.spec),
    belief=unit_snapshot(value.belief))

using .FinalProject: TimeScaleSpec, RunConfig, reporting_rate, reporting_stddev,
    reporting_horizon_label, time_metadata, resolved_settings, write_configuration_metadata

# Compare ordinary research records recursively without relying on object identity or module types.
function unit_snapshot(value)
    if value isa Number || value isa AbstractString || value isa Symbol || value === nothing
        return value
    elseif value isa AbstractArray
        return eltype(value) <: Number ? copy(value) : map(unit_snapshot, value)
    elseif value isa AbstractDict
        return Dict(key => unit_snapshot(item) for (key, item) in value)
    end
    names = fieldnames(typeof(value))
    return NamedTuple{names}(map(name -> unit_snapshot(getfield(value, name)), names))
end

# Literal fixture overrides are per tick, so explicitly rebase the editable source before using them.
function unit_fixture_settings()
    settings = rebase_settings(TOML.parsefile(joinpath(@__DIR__, "..", "configs", "baseline.toml")), 1.0)
    settings["run"]["periods"] = 3
    settings["dealer"]["policy"] = "legacy_as"
    settings["dealer"]["model"] = Dict("specialist_noise_std"=>0.0,"integrated_noise_std"=>0.0)
    return settings
end

@testset "Legacy units and direct constructors remain per tick" begin
    settings = unit_fixture_settings()
    delete!(settings, "time")
    original = deepcopy(settings)
    config = load_config(settings)
    @test settings == original
    @test config.time.parameter_horizon_ticks == config.time.reporting_horizon_ticks == 1.0
    @test config.time.tick_duration_seconds === nothing
    channel = VarianceChannel(4e-7, 0.05, 0.9, 0.01, 1e-7, 2e-5)
    factor = FinalProject.FactorSpec("direct", 0.7, 0.02, channel)
    fundamental = FinalProject.FundamentalSpec(100.0, 0.001, 0.05, 0.07, 0.5, 2.0, 0.01, [factor])
    @test fundamental.factors[1].variance.omega == 4e-7
    @test fundamental.factors[1].drift == 0.02 && fundamental.jump_rate == 0.07
    for count in 9:14
        direct = RunConfig((getfield(config, name) for name in fieldnames(RunConfig)[1:count])...)
        @test direct.fundamentals === config.fundamentals
        @test direct.pairs === config.pairs
        @test direct.time.parameter_horizon_ticks == direct.time.reporting_horizon_ticks == 1.0
    end
    partial = deepcopy(settings)
    partial["time"] = Dict("tick_duration_seconds" => 60.0)
    @test load_config(partial).time.reporting_horizon_ticks == 1.0
    partial["time"] = Dict("parameter_horizon_ticks" => 2.5)
    @test load_config(partial).time.reporting_horizon_ticks == 2.5
end

@testset "Exact field map and horizon rebasing" begin
    raw = unit_fixture_settings()
    raw["fundamentals"]["log_growth"] = 0.0003
    raw["fundamentals"]["factors"][1]["drift"] = -0.0002
    raw["fundamentals"]["factors"][1]["initial_variance"] = 3e-5
    original = deepcopy(raw)
    annual = rebase_settings(raw, 525600.0)
    @test raw == original
    @test annual["fundamentals"]["log_growth"] == raw["fundamentals"]["log_growth"] * 525600.0
    @test annual["fundamentals"]["jump_rate"] == raw["fundamentals"]["jump_rate"] * 525600.0
    for (old, new) in zip(raw["fundamentals"]["factors"], annual["fundamentals"]["factors"])
        for key in ("drift", "omega", "zeta", "initial_variance")
            haskey(old, key) ? (@test new[key] == old[key] * 525600.0) : (@test !haskey(new, key))
        end
        for key in ("alpha", "beta", "eta", "weight", "id")
            @test new[key] == old[key]
        end
    end
    for (old, new) in zip(raw["pairs"], annual["pairs"])
        for key in ("correction_1", "correction_2")
            @test new[key] == old[key] * 525600.0
        end
        for key in ("residual_sigma_1", "residual_sigma_2")
            @test new[key] == old[key] * sqrt(525600.0)
        end
        for key in setdiff(keys(old), ["correction_1", "correction_2", "residual_sigma_1", "residual_sigma_2"])
            @test new[key] == old[key]
        end
    end
    for key in ("jump_scale", "jump_magnitude_mean", "jump_up_probability", "initial_price", "max_substep")
        @test annual["fundamentals"][key] == raw["fundamentals"][key]
    end
    for key in ("flow", "dealer", "run", "exchange", "book", "latency", "margin", "output")
        @test annual[key] == raw[key]
    end
    annual["time"]["reporting_horizon_ticks"] = 1440.0
    daily = rebase_settings(annual, 1440.0)
    @test daily["time"]["reporting_horizon_ticks"] == 1440.0
    @test annual["time"]["parameter_horizon_ticks"] == 525600.0
    implicit = deepcopy(annual)
    delete!(implicit["time"], "reporting_horizon_ticks")
    @test rebase_settings(implicit, 1440.0)["time"]["reporting_horizon_ticks"] == 525600.0
    for source in (annual, daily, rebase_settings(annual, 0.25))
        config, expected = load_config(source), load_config(raw)
        @test config.fundamentals.log_growth ≈ expected.fundamentals.log_growth rtol = 2e-15
        @test config.fundamentals.jump_rate ≈ expected.fundamentals.jump_rate rtol = 2e-15
        for (factor, target) in zip(config.fundamentals.factors, expected.fundamentals.factors)
            @test factor.drift ≈ target.drift rtol = 2e-15
            for key in fieldnames(VarianceChannel)
                @test getfield(factor.variance, key) ≈ getfield(target.variance, key) rtol = 2e-15
            end
        end
        for (pair, target) in zip(config.pairs, expected.pairs), key in (:correction_1, :correction_2, :residual_sigma_1, :residual_sigma_2)
            @test getfield(pair, key) ≈ getfield(target, key) rtol = 2e-15
        end
    end
    # Default v0 must use normalized jump intensity and channel inputs before applying the benchmark.
    no_initial = deepcopy(annual)
    foreach(factor -> delete!(factor, "initial_variance"), no_initial["fundamentals"]["factors"])
    config = load_config(no_initial)
    market = config.fundamentals
    j2 = market.jump_rate * market.jump_scale^2 * (market.jump_magnitude_mean + market.jump_magnitude_mean^2)
    for factor in market.factors
        v = factor.variance
        @test v.initial_variance == (v.omega + v.eta * j2 + v.zeta) / (1 - v.alpha - v.beta)
    end
    explicit = deepcopy(no_initial)
    for (source, factor) in zip(explicit["fundamentals"]["factors"], market.factors)
        source["initial_variance"] = factor.variance.initial_variance * 525600.0
    end
    for (factor, expected) in zip(load_config(explicit).fundamentals.factors, market.factors)
        @test factor.variance.initial_variance ≈ expected.variance.initial_variance rtol = 2e-15
    end
    @test load_config(annual).fundamentals.factors[1].variance.initial_variance ≈ 3e-5 rtol = 2e-15
end

@testset "Invalid unit inputs and nonrepresentable conversions fail explicitly" begin
    raw = unit_fixture_settings()
    for key in ("parameter_horizon_ticks", "reporting_horizon_ticks", "tick_duration_seconds"),
        value in (0, -1, NaN, Inf, -Inf, true, false, "60", nothing)
        settings = deepcopy(raw)
        settings["time"] = Dict(key => value)
        @test_throws ArgumentError load_config(settings)
    end
    for table in ([], "minute", 60, Dict("parameter_horizon_tick" => 1.0))
        settings = deepcopy(raw)
        settings["time"] = table
        @test_throws ArgumentError load_config(settings)
    end
    for horizon in (0, -1, NaN, Inf, true, big"1e-1000", big"1e1000")
        @test_throws ArgumentError rebase_settings(raw, horizon)
    end
    @test_throws ArgumentError TimeScaleSpec(1e200, 1e200, 1.0)
    @test_throws ArgumentError TimeScaleSpec(1e-200, 1e-200, 1.0)
    for (scope, key) in ((:market, "jump_rate"), (:market, "log_growth"), (:factor, "initial_variance"), (:pair, "residual_sigma_1"))
        settings = deepcopy(raw)
        settings["time"] = Dict("parameter_horizon_ticks" => 1e200)
        table = scope === :market ? settings["fundamentals"] : scope === :factor ? settings["fundamentals"]["factors"][1] : settings["pairs"][1]
        table[key] = 1e-300
        @test_throws ArgumentError load_config(settings)
    end
    settings = deepcopy(raw)
    settings["fundamentals"]["log_growth"] = 1e300
    @test_throws ArgumentError rebase_settings(settings, 1e200)
    settings = deepcopy(raw)
    settings["time"] = Dict("tick_duration_seconds" => 1e308, "reporting_horizon_ticks" => 1.0)
    @test_throws ArgumentError load_config(settings)  # Three elapsed ticks overflow physical duration.
    settings = deepcopy(raw)
    settings["time"] = Dict("tick_duration_seconds" => nextfloat(0.0), "reporting_horizon_ticks" => 1.0)
    @test_throws ArgumentError load_config(settings)  # Actual regular spacing underflows seconds.
    @test FinalProject.checked_unit_scale(1e-300, 1e300, 1e-300, "test") ≈ 1e300
    @test FinalProject.checked_unit_scale(1e300, 1e-300, 1e300, "test") ≈ 1e-300
    # Zero remains representable even when the horizon ratio itself exceeds Float64 range.
    @test FinalProject.checked_unit_scale(0.0, 1e300, 1e-300, "test") == 0.0
    extreme = rebase_settings(rebase_settings(raw, 1e-160), 1e160)
    @test extreme["fundamentals"]["factors"][1]["drift"] == 0.0
    @test load_config(extreme).fundamentals.factors[1].variance.omega ≈
        load_config(raw).fundamentals.factors[1].variance.omega rtol = 2e-15
    # A subnormal intermediate ratio must not discard precision from a normal final coefficient.
    expected = Float64(BigFloat(1e300) * BigFloat(1e-310) / BigFloat(1e10))
    @test FinalProject.checked_unit_scale(1e300, 1e-310, 1e10, "test") ≈ expected rtol = 2e-15
    extreme_source = deepcopy(raw)
    extreme_source["time"] = Dict("parameter_horizon_ticks" => 1e10)
    for table in (extreme_source["fundamentals"], extreme_source["fundamentals"]["factors"]..., extreme_source["pairs"]...)
        for key in ("log_growth", "jump_rate", "drift", "omega", "zeta", "correction_1", "correction_2", "residual_sigma_1", "residual_sigma_2")
            haskey(table, key) && (table[key] = 1e300)
        end
    end
    rebased = rebase_settings(extreme_source, 1e-310)
    expected_sigma = Float64(BigFloat(1e300) * sqrt(BigFloat(1e-310) / BigFloat(1e10)))
    @test rebased["pairs"][1]["residual_sigma_1"] ≈ expected_sigma rtol = 2e-15
end

@testset "Reporting and physical labels cannot alter simulation or private agent inputs" begin
    raw = unit_fixture_settings()
    year = deepcopy(raw)
    day = deepcopy(raw)
    year["time"]["reporting_horizon_ticks"] = 525600.0
    day["time"]["reporting_horizon_ticks"] = 1440.0
    configs = load_config.((year, day))
    draws = map(config -> draw_primitives(Xoshiro(config.seed), config), configs)
    paths = map(reference_path, configs, draws)
    runs = map(simulate, configs, paths, draws)
    @test unit_snapshot(draws[1]) == unit_snapshot(draws[2])
    @test isequal(unit_snapshot(paths[1]), unit_snapshot(paths[2]))
    @test isequal(unit_snapshot(runs[1]), unit_snapshot(runs[2]))
    seconds = deepcopy(day)
    seconds["time"]["tick_duration_seconds"] = 1.0
    second_config = load_config(seconds)
    second_draws = draw_primitives(Xoshiro(second_config.seed), second_config)
    @test unit_snapshot(second_draws) == unit_snapshot(draws[2])
    @test isequal(unit_snapshot(reference_path(second_config, second_draws)), unit_snapshot(paths[2]))
    @test isequal(unit_snapshot(simulate(second_config, paths[2], second_draws)), unit_snapshot(runs[2]))
    @test reporting_horizon_label(configs[2]) == "1440 ticks (1 day)"
    @test reporting_horizon_label(configs[1]) == "525600 ticks (365 days)"
    seconds["time"]["reporting_horizon_ticks"] = 86400.0
    @test reporting_horizon_label(load_config(seconds)) == "86400 ticks (1 day)"
    @test time_metadata(configs[2])["elapsed_seconds"] == 180.0
    @test time_metadata(configs[2])["regular_substep_seconds"] == 1.0
    @test time_metadata(second_config)["regular_substep_seconds"] == 1 / 60
    for (config, path) in zip(configs, paths)
        R = config.time.reporting_horizon_ticks
        @test reporting_rate(path.factor_variances, config) == R .* path.factor_variances
        @test reporting_rate(path.market_diffusion_variance, config) == R .* path.market_diffusion_variance
        @test reporting_rate(path.spread_diffusion_variance, config) == R .* path.spread_diffusion_variance
        @test reporting_rate(path.jump_variance_rate, config) == R * path.jump_variance_rate
        @test reporting_stddev(sqrt.(path.market_diffusion_variance), config) == sqrt(R) .* sqrt.(path.market_diffusion_variance)
        for retain in (false, true)
            audited = reference_path(config, draws[1]; retain_trace = retain)
            parts = FinalProject.variance_contribution_series(audited, config, 1)
            scaled = map(name -> reporting_rate(getproperty(parts, name), config), (:baseline, :continuous, :jump, :brownian))
            expected = retain ? audited.trace.factor_variances[1, :] : audited.factor_variances[1, :]
            @test sum(scaled) ≈ R .* expected
        end
        comparison = FinalProject.aligned_tick_integrated_variance(path, 1)
        @test comparison.ending_times == 1:config.periods
        @test comparison.numerical == path.factor_integrated_variance[1, 2:end]
        @test comparison.conditional == path.factor_conditional_iv[1, 1:end-1]
    end
    delete!(day, "time")
    @test reporting_horizon_label(load_config(day)) == "1 tick"
    @test_throws ArgumentError reporting_rate(1e308, configs[1])
end

@testset "Resolved configurations replay once and active examples load" begin
    for filename in ("baseline.toml", "single_pair.toml", "retention.toml")
        source = TOML.parsefile(joinpath(@__DIR__, "..", "configs", filename))
        original = deepcopy(source)
        config = load_config(source)
        @test source == original
        @test config.periods == source["run"]["periods"]
        @test config.time.parameter_horizon_ticks == config.time.reporting_horizon_ticks == 525600.0
        resolved = resolved_settings(config, source)
        @test resolved["time"]["parameter_horizon_ticks"] == 1.0
        @test resolved["time"]["reporting_horizon_ticks"] == 525600.0
        @test all(factor -> haskey(factor, "initial_variance"), resolved["fundamentals"]["factors"])
        mktempdir() do directory
            write_configuration_metadata(directory, source, config)
            replay = load_config(joinpath(directory, "resolved_config.toml"))
            @test unit_snapshot(replay.fundamentals) == unit_snapshot(config.fundamentals)
            @test unit_snapshot(replay.pairs) == unit_snapshot(config.pairs)
            @test TOML.parsefile(joinpath(directory, "unit_metadata.toml"))["parameter_horizon_ticks"] == 525600.0
        end
    end
    base = TOML.parsefile(joinpath(@__DIR__, "..", "configs", "baseline.toml"))
    sweep = TOML.parsefile(joinpath(@__DIR__, "..", "configs", "sensitivity.toml"))["sweep"]
    @test sweep[2]["values"] == [10512.0, 31536.0]
    for gamma in sweep[1]["start"]:sweep[1]["step"]:sweep[1]["stop"], correction in sweep[2]["values"]
        settings = deepcopy(base)
        settings["dealer"]["gamma"] = gamma
        settings["pairs"][1]["correction_1"] = correction
        @test load_config(settings).pairs[1].correction_1 ≈ correction / 525600.0
    end
end
