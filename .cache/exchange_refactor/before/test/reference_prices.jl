using TOML
using .FinalProject: MarketEvent, VarianceChannel, channel_variance, validate_variance,
    conditional_integrated_variance, conditional_variance_coefficients, coarsen_primitives,
    jump_variance_rate, informed_jump_signal, AgentContext, Arbitrageur, baseline_agents, agent_context

# Configure focused mechanisms through the same TOML loader used by the project entry point.
function dgp_fixture(; periods = 2, step = 0.05, mutate = settings -> nothing)
    settings = rebase_settings(TOML.parsefile(joinpath(@__DIR__, "..", "configs", "baseline.toml")), 1.0)
    settings["run"]["periods"] = periods
    settings["fundamentals"]["max_substep"] = step
    settings["fundamentals"]["log_growth"] = 0.0
    mutate(settings)
    return mktemp() do file, io
        TOML.print(io, settings)
        close(io)
        load_config(file)
    end
end

# A zero Brownian realization isolates deterministic correction and discrete event effects.
function zero_brownian!(draws)
    fill!(draws.factor_return_increments, 0.0)
    fill!(draws.factor_variance_increments, 0.0)
    fill!(draws.residual_increments, 0.0)
    return draws
end

# Compare public results with and without full numerical history, including boundary events.
@testset "Rolling generation retains only public states by default" begin
    for periods in (0, 3)
        config = dgp_fixture(; periods)
        events = periods == 0 ? MarketEvent[] : [MarketEvent(1, 0.1375, 1, 2, 0.02),
            MarketEvent(2, 0.1375, -1, 1, -0.01), MarketEvent(3, 1.0, 1, 0, 0.0),
            MarketEvent(4, 3.0, 1, 3, 0.03)]
        retained = trues(length(config.pairs), length(events))
        draws = draw_primitives(Xoshiro(37), config; events, retention_marks = retained)
        compact = reference_path(config, draws)
        audited = reference_path(config, draws; retain_trace = true)
        @test compact.trace === nothing
        @test audited.trace isa FinalProject.ReferenceTrace
        for field in fieldnames(FinalProject.ReferencePath)
            field === :trace && continue
            if field === :event_records
                # Snapshot structs contain separate vectors; compare their values rather than identity.
                @test length(compact.event_records) == length(audited.event_records)
                for (actual, expected) in zip(compact.event_records, audited.event_records)
                    for name in fieldnames(FinalProject.MarketEventRecord)
                        @test isequal(getfield(actual, name), getfield(expected, name))
                    end
                end
                continue
            end
            @test isequal(getfield(compact, field), getfield(audited, field))
        end
        compact_run, audit_run = simulate(config, compact, draws), simulate(config, audited, draws)
        @test compact_run.fills == audit_run.fills
        @test compact_run.closing_quotes == audit_run.closing_quotes
        @test compact_run.dealer_inventory == audit_run.dealer_inventory
        @test compact_run.venue_cash == audit_run.venue_cash
        @test Base.summarysize(compact) < Base.summarysize(audited)
    end
    # Subdividing the same public horizon must not enlarge the returned path's storage.
    coarse, fine = dgp_fixture(periods = 3, step = 0.05), dgp_fixture(periods = 3, step = 0.005)
    coarse_path = reference_path(coarse, draw_primitives(Xoshiro(1), coarse; events = MarketEvent[]))
    fine_path = reference_path(fine, draw_primitives(Xoshiro(1), fine; events = MarketEvent[]))
    @test Base.summarysize(coarse_path) == Base.summarysize(fine_path)
end

# Evaluate every discrete update directly from the document, independently of the production helpers.
@testset "Equation-by-equation DGP audit" begin
    config = dgp_fixture(periods = 2, mutate = settings -> begin
        settings["fundamentals"]["log_growth"] = 0.002
        settings["fundamentals"]["factors"][1]["drift"] = 0.01
        settings["fundamentals"]["factors"][2]["drift"] = -0.004
    end)
    events = [MarketEvent(1, 0.1375, 1, 2, 0.02), MarketEvent(2, 0.1375, -1, 1, -0.01),
        MarketEvent(3, 1.0, 1, 0, 0.0), MarketEvent(4, 1.875, -1, 3, -0.03), MarketEvent(5, 2.0, 1, 1, 0.01)]
    retained = Bool[false true true false true; true false false true false]
    draws = draw_primitives(Xoshiro(37), config; events, retention_marks = retained)
    path = reference_path(config, draws; retain_trace = true)
    trace = path.trace
    for interval in 1:length(draws.mesh)-1
        left, right = draws.mesh[interval], draws.mesh[interval + 1]
        dt = right - left
        tick = floor(Int, left)
        anchor_column = searchsortedfirst(draws.mesh, Float64(tick))
        hits = findall(event -> event.time == right, events)
        net_jump = sum(events[index].mark for index in hits; init = 0.0)
        squared_marks = sum(events[index].mark^2 for index in hits; init = 0.0)
        previous_q = isinteger(left) ? 0.0 : trace.jump_variation[interval]
        @test trace.jump_variation[interval + 1] ≈ previous_q + squared_marks
        common_move = config.fundamentals.log_growth * dt
        for (factor_index, factor) in enumerate(config.fundamentals.factors)
            variance = trace.factor_variances[factor_index, interval]
            innovation = sqrt(variance) * draws.factor_return_increments[factor_index, interval]
            factor_move = factor.drift * dt + innovation
            common_move += factor.weight * factor_move
            @test trace.factor_levels[factor_index, interval + 1] - trace.factor_levels[factor_index, interval] ≈ factor_move atol = 1e-14
            previous_c = isinteger(left) ? 0.0 : trace.continuous_innovations[factor_index, interval]
            previous_b = isinteger(left) ? 0.0 : trace.variance_brownian[factor_index, interval]
            previous_iv = isinteger(left) ? 0.0 : trace.integrated_variance[factor_index, interval]
            c = previous_c + innovation
            b = previous_b + draws.factor_variance_increments[factor_index, interval]
            @test trace.continuous_innovations[factor_index, interval + 1] ≈ c
            @test trace.variance_brownian[factor_index, interval + 1] ≈ b
            @test trace.integrated_variance[factor_index, interval + 1] ≈ previous_iv + variance * dt
            channel = factor.variance
            u = right - tick
            anchor = trace.factor_variances[factor_index, anchor_column]
            expected_variance = (1 - u) * anchor + u * (channel.omega + channel.beta * anchor) +
                channel.alpha * c^2 + channel.eta * (previous_q + squared_marks) + channel.zeta * b^2
            @test trace.factor_variances[factor_index, interval + 1] ≈ expected_variance
        end
        @test trace.market_increments[interval] ≈ common_move
        @test trace.market_log_prices[interval + 1] - trace.market_log_prices[interval] ≈ common_move + net_jump atol = 1e-14
        for (pair_index, pair) in enumerate(config.pairs)
            asset = 2pair_index - 1
            gap = trace.gaps[pair_index, interval]
            first_move = pair.loading_1 * (common_move + net_jump) - pair.correction_1 * gap * dt +
                pair.residual_sigma_1 * draws.residual_increments[asset, interval]
            second_move = pair.loading_2 * (common_move + net_jump) + pair.correction_2 * gap * dt +
                pair.residual_sigma_2 * draws.residual_increments[asset + 1, interval]
            @test trace.asset_log_prices[asset, interval + 1] - trace.asset_log_prices[asset, interval] ≈ first_move atol = 1e-14
            @test trace.asset_log_prices[asset + 1, interval + 1] - trace.asset_log_prices[asset + 1, interval] ≈ second_move atol = 1e-14
            chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
            shift = sum(retained[pair_index, index] * chi * events[index].mark for index in hits; init = 0.0)
            @test trace.spread_targets[pair_index, interval + 1] - trace.spread_targets[pair_index, interval] ≈ shift atol = 1e-14
            @test trace.gaps[pair_index, interval + 1] ≈ trace.asset_log_prices[asset, interval + 1] -
                pair.hedge_ratio * trace.asset_log_prices[asset + 1, interval + 1] - trace.spread_targets[pair_index, interval + 1]
        end
    end
    spec = config.fundamentals
    j2 = spec.jump_rate * spec.jump_scale^2 * (spec.jump_magnitude_mean + spec.jump_magnitude_mean^2)
    @test path.jump_variance_rate ≈ j2
    for time in simulation_timestamps(config)
        column = time + 1
        market_diffusion = sum(factor.weight^2 * path.factor_variances[index, column] for (index, factor) in enumerate(spec.factors))
        @test path.market_diffusion_variance[column] ≈ market_diffusion
        for (pair_index, pair) in enumerate(config.pairs)
            chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
            @test path.spread_diffusion_variance[pair_index, column] ≈ chi^2 * market_diffusion +
                pair.residual_sigma_1^2 + pair.hedge_ratio^2 * pair.residual_sigma_2^2
            for (leg, loading, sigma) in ((1, pair.loading_1, pair.residual_sigma_1), (2, pair.loading_2, pair.residual_sigma_2))
                asset = 2pair_index - 2 + leg
                rates = FinalProject.asset_variance_rates(path, config, asset, time)
                expected = loading^2 * market_diffusion + sigma^2
                @test rates.diffusion_log_variance_rate ≈ expected
                @test rates.total_log_variance_rate ≈ expected + loading^2 * j2
                @test rates.price_diffusion_variance_rate ≈ exp(2 * path.asset_log_prices[asset, column]) * expected
            end
        end
    end
end

@testset "Numerical coefficients and interval conventions" begin
    setprecision(256) do
        for alpha in (0.0, 1e-12, 1e-6, 0.001, 0.05, 0.9)
            exact_alpha = BigFloat(alpha)
            exact_a = iszero(alpha) ? BigFloat(1) : expm1(exact_alpha) / exact_alpha
            exact_d = iszero(alpha) ? BigFloat(0.5) : (expm1(exact_alpha) - exact_alpha) / exact_alpha^2
            actual = conditional_variance_coefficients(alpha)
            @test actual.a ≈ Float64(exact_a) rtol = 1e-13
            @test actual.d ≈ Float64(exact_d) rtol = 1e-12
        end
    end
    rounded = dgp_fixture(periods = 1, step = 0.06,
        mutate = settings -> (settings["pairs"][1]["correction_1"] = 1.66))
    @test length(draw_primitives(Xoshiro(1), rounded; events = MarketEvent[]).mesh) == 18
    larger_maximum = dgp_fixture(periods = 1, step = 2.0, mutate = settings -> begin
        for pair in settings["pairs"]
            pair["correction_1"] = pair["correction_2"] = 0.01
        end
    end)
    @test draw_primitives(Xoshiro(1), larger_maximum; events = MarketEvent[]).mesh == [0.0, 1.0]
    initial_only = dgp_fixture(periods = 0)
    initial_draws = draw_primitives(Xoshiro(1), initial_only)
    initial_path = reference_path(initial_only, initial_draws)
    @test simulation_timestamps(initial_path) == 0:0
    @test size(initial_path.reference_prices) == (4, 1)
    @test length(simulate(initial_only, initial_path, initial_draws).observations) == 1
    comparison = FinalProject.aligned_tick_integrated_variance(initial_path, 1)
    @test isempty(comparison.ending_times) && isempty(comparison.numerical) && isempty(comparison.conditional)
    config = dgp_fixture(periods = 2)
    path = reference_path(config, draw_primitives(Xoshiro(1), config))
    comparison = FinalProject.aligned_tick_integrated_variance(path, 1)
    @test collect(comparison.ending_times) == [1, 2]
    @test comparison.numerical == path.factor_integrated_variance[1, 2:3]
    @test comparison.conditional == path.factor_conditional_iv[1, 1:2]
end

@testset "Nonzero market drift forces a nonzero spread gap" begin
    errors = Float64[]
    for step in (0.05, 0.025)
        config = dgp_fixture(periods = 8, step = step, mutate = settings -> begin
            settings["fundamentals"]["log_growth"] = 0.001
            settings["fundamentals"]["jump_rate"] = 0.0
        end)
        path = reference_path(config, zero_brownian!(draw_primitives(Xoshiro(3), config)))
        pair = config.pairs[1]
        chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
        kappa = pair.correction_1 + pair.hedge_ratio * pair.correction_2
        stationary_center = chi * 0.001 / kappa
        exact = stationary_center * (1 - exp(-kappa * config.periods))
        @test path.gaps[1, end] > 0
        @test path.spread_targets[1, end] == pair.initial_target
        push!(errors, abs(path.gaps[1, end] - exact))
    end
    @test errors[2] < errors[1]
end

@testset "Variance channel algebra and validation" begin
    @test_throws ArgumentError validate_variance(VarianceChannel(1.0, 0.1, 0.9, 0.0, 0.0, 1.0))
    @test_throws ArgumentError validate_variance(VarianceChannel(-1.0, 0.0, 0.5, 0.0, 0.0, 1.0))
    @test_throws ArgumentError validate_variance(VarianceChannel(1.0, 0.0, 0.5, 0.0, -1.0, 1.0))
    @test conditional_variance_coefficients(0.0) == (a = 1.0, d = 0.5)
    @test conditional_variance_coefficients(1e-10).d ≈ 0.5 atol = 1e-10
    config = dgp_fixture()
    draws = draw_primitives(Xoshiro(5010), config)
    path = reference_path(config, draws; retain_trace = true)
    @test all(path.trace.factor_variances .>= 0)
    @test path.trace.factor_variances ≈ path.trace.variance_baseline + path.trace.continuous_feedback +
        path.trace.jump_feedback + path.trace.brownian_feedback
    for tick in 1:config.periods, (factor, spec) in enumerate(config.fundamentals.factors)
        channel = spec.variance
        column = tick + 1
        @test path.factor_variances[factor, column] ≈ channel.omega +
            channel.beta * path.factor_variances[factor, column - 1] +
            channel.alpha * path.continuous_innovations[factor, column]^2 +
            channel.eta * path.jump_variation[column] + channel.zeta * path.variance_brownian[factor, column]^2
        coefficients = conditional_variance_coefficients(channel.alpha)
        c = coefficients.a + (channel.beta - 1) * coefficients.d
        @test path.factor_conditional_iv[factor, column] ≈ coefficients.a * channel.omega +
            (1 - channel.beta) * coefficients.d * (channel.eta * path.jump_variance_rate + channel.zeta) +
            channel.beta * path.factor_conditional_iv[factor, column - 1] +
            channel.alpha * c * path.continuous_innovations[factor, column]^2 +
            channel.eta * c * path.jump_variation[column] + channel.zeta * c * path.variance_brownian[factor, column]^2
    end
    @test_throws ArgumentError dgp_fixture(step = 1.0, mutate = settings -> (settings["pairs"][1]["correction_1"] = 2.0))
    @test_throws ArgumentError dgp_fixture(mutate = settings -> (settings["pairs"][1]["initial_target"] = 10.0))
    overflow = dgp_fixture(periods = 1, mutate = settings -> begin
        settings["fundamentals"]["log_growth"] = 1_000.0
        for pair in settings["pairs"]
            pair["loading_1"] = pair["loading_2"] = 0.0
        end
    end)
    @test_throws ArgumentError reference_path(overflow, draw_primitives(Xoshiro(1), overflow))
end

@testset "Cumulative Brownian variance driver" begin
    config = dgp_fixture(periods = 1, step = 0.5, mutate = settings -> begin
        for factor in settings["fundamentals"]["factors"]
            factor["alpha"], factor["eta"], factor["zeta"] = 0.0, 0.0, 0.00001
        end
    end)
    draws = zero_brownian!(draw_primitives(Xoshiro(4), config; events = MarketEvent[]))
    draws.factor_variance_increments[1, :] .= [0.5, -0.5]
    path = reference_path(config, draws; retain_trace = true)
    channel = config.fundamentals.factors[1].variance
    anchor = channel.initial_variance
    @test path.trace.factor_variances[1, 2] ≈ 0.5anchor + 0.5(channel.omega + channel.beta * anchor) + channel.zeta * 0.25
    @test path.factor_variances[1, 2] ≈ channel.omega + channel.beta * anchor
    @test path.trace.brownian_feedback[1, 3] == 0
    @test path.variance_brownian[1, 2] == 0
end

@testset "Signed events, individual squared marks and retention" begin
    config = dgp_fixture(periods = 1)
    events = [MarketEvent(1, 0.5, 1, 2, 0.02), MarketEvent(2, 0.5, -1, 2, -0.02),
        MarketEvent(3, 1.0, 1, 3, 0.03), MarketEvent(4, 1.0, -1, 0, 0.0)]
    retained = Bool[false true true true; true false false false]
    draws = zero_brownian!(draw_primitives(Xoshiro(7), config; events, retention_marks = retained))
    path = reference_path(config, draws)
    @test length(path.event_records) == 4
    @test path.jump_variation[2] ≈ 2 * 0.02^2 + 0.03^2
    @test path.market_jump_returns[2] ≈ 0.03
    @test path.market_log_prices[2] - path.market_log_prices[1] ≈ 0.03
    @test path.factor_levels[:, 2] == zeros(length(config.fundamentals.factors))
    for (event_index, record) in enumerate(path.event_records)
        @test record.market_after - record.market_before ≈ record.event.mark atol = 1e-15
        for (factor, spec) in enumerate(config.fundamentals.factors)
            @test record.variance_after[factor] - record.variance_before[factor] ≈
                spec.variance.eta * record.event.mark^2 atol = 1e-18
        end
        for (pair_index, pair) in enumerate(config.pairs)
            asset = 2pair_index - 1
            @test record.asset_logs_after[asset] - record.asset_logs_before[asset] ≈ pair.loading_1 * record.event.mark atol = 2e-15
            @test record.asset_logs_after[asset + 1] - record.asset_logs_before[asset + 1] ≈ pair.loading_2 * record.event.mark atol = 2e-15
            chi = pair.loading_1 - pair.hedge_ratio * pair.loading_2
            @test record.spread_after[pair_index] - record.spread_before[pair_index] ≈ chi * record.event.mark atol = 2e-15
            @test record.target_after[pair_index] - record.target_before[pair_index] ≈
                retained[pair_index, event_index] * chi * record.event.mark atol = 2e-15
            @test record.gap_after[pair_index] - record.gap_before[pair_index] ≈
                !retained[pair_index, event_index] * chi * record.event.mark atol = 2e-15
        end
    end
    @test path.spread_targets[:, 2] == last(path.event_records).target_after
    @test informed_jump_signal(path, 0, 1).event_time == 0.5
    @test informed_jump_signal(path, 0, 1).next_jump == 0.02
    @test informed_jump_signal(path, 0, 0).jump_time == 0
    @test informed_jump_signal(path, 1, 100).jump_time == 0
    quiet = reference_path(config, zero_brownian!(draw_primitives(Xoshiro(7), config; events = MarketEvent[])))
    @test quiet.factor_conditional_iv[:, 1] == path.factor_conditional_iv[:, 1]
end

@testset "Pair identities and deterministic error correction" begin
    errors = Float64[]
    for step in (0.1, 0.05, 0.025)
        config = dgp_fixture(periods = 3, step = step, mutate = settings -> begin
            settings["pairs"][1]["initial_gap"] = 0.2
            for pair in settings["pairs"]
                pair["residual_sigma_1"] = pair["residual_sigma_2"] = 0.0
            end
        end)
        path = reference_path(config, zero_brownian!(draw_primitives(Xoshiro(8), config; events = MarketEvent[])); retain_trace = true)
        for (index, pair) in enumerate(config.pairs)
            asset = 2index - 1
            @test path.trace.gaps[index, :] ≈ path.trace.asset_log_prices[asset, :] -
                pair.hedge_ratio * path.trace.asset_log_prices[asset + 1, :] - path.trace.spread_targets[index, :]
        end
        pair = config.pairs[1]
        exact = pair.initial_gap * exp(-(pair.correction_1 + pair.hedge_ratio * pair.correction_2) * config.periods)
        push!(errors, abs(path.gaps[1, end] - exact))
    end
    @test errors[3] < errors[2] < errors[1]
    config = dgp_fixture(periods = 1, mutate = settings -> begin
        settings["pairs"][1]["loading_1"] = settings["pairs"][1]["hedge_ratio"] * settings["pairs"][1]["loading_2"]
    end)
    draws = zero_brownian!(draw_primitives(Xoshiro(2), config; events = [MarketEvent(1, 1.0, 1, 2, 0.02)]))
    path = reference_path(config, draws)
    @test path.spreads[1, end] ≈ path.spreads[1, 1] atol = 2e-15
    @test path.spreads[2, end] - path.spreads[2, 1] ≈
        (config.pairs[2].loading_1 - config.pairs[2].hedge_ratio * config.pairs[2].loading_2) * 0.02 atol = 2e-15
end

@testset "Named stream replay and isolation" begin
    config = dgp_fixture(periods = 4)
    draws = draw_primitives(Xoshiro(5010), config)
    replay = draw_primitives(Xoshiro(5010), config)
    @test all(getfield(draws, name) == getfield(replay, name) for name in fieldnames(PrimitivePaths))
    path = reference_path(config, draws)
    one = dgp_fixture(periods = 4, mutate = settings -> pop!(settings["pairs"]))
    one_draws = draw_primitives(Xoshiro(5010), one)
    one_path = reference_path(one, one_draws)
    @test draws.events == one_draws.events
    @test draws.factor_return_increments == one_draws.factor_return_increments
    @test draws.residual_increments[1:2, :] == one_draws.residual_increments
    @test path.market_log_prices == one_path.market_log_prices
    @test path.factor_variances == one_path.factor_variances
    @test path.reference_prices[1:2, :] == one_path.reference_prices
    retained = dgp_fixture(periods = 4, mutate = settings -> foreach(pair -> (pair["retention_probability"] = 1.0), settings["pairs"]))
    retained_path = reference_path(retained, draw_primitives(Xoshiro(5010), retained))
    @test retained_path.market_log_prices == path.market_log_prices
    @test retained_path.factor_variances == path.factor_variances
    drifted = dgp_fixture(periods = 4, mutate = settings -> (settings["fundamentals"]["factors"][1]["drift"] = 0.01))
    drifted_path = reference_path(drifted, draw_primitives(Xoshiro(5010), drifted))
    @test drifted_path.factor_variances == path.factor_variances
    @test drifted_path.factor_levels[1, :] - path.factor_levels[1, :] ≈ 0.01 .* collect(0:4)
    upward = dgp_fixture(periods = 20, mutate = settings -> begin
        settings["fundamentals"]["jump_rate"] = 1.0
        settings["fundamentals"]["jump_up_probability"] = 1.0
    end)
    upward_draws = zero_brownian!(draw_primitives(Xoshiro(9), upward))
    upward_path = reference_path(upward, upward_draws)
    @test all(event.sign == 1 for event in upward_draws.events)
    @test upward_path.market_log_prices[end] - upward_path.market_log_prices[1] ≈
        sum(event.mark for event in upward_draws.events) atol = 1e-14
    @test any(event.mark > 0 for event in upward_draws.events)
    mean = 2.0
    magnitudes = [FinalProject.poisson_magnitude(Xoshiro(seed), mean) for seed in 1:5000]
    @test any(iszero, magnitudes)
    @test sum(magnitudes) / length(magnitudes) ≈ mean atol = 0.08
    @test sum(value^2 for value in magnitudes) / length(magnitudes) ≈ mean + mean^2 atol = 0.3
end

@testset "Conditional IV moments and coupled refinement" begin
    fine_config = dgp_fixture(periods = 1, step = 0.0125)
    medium_config = dgp_fixture(periods = 1, step = 0.025)
    coarse_config = dgp_fixture(periods = 1, step = 0.05)
    samples, coarse_error, medium_error = Float64[], Float64[], Float64[]
    for seed in 1:600
        fine = draw_primitives(Xoshiro(seed), fine_config)
        medium = coarsen_primitives(fine, medium_config)
        coarse = coarsen_primitives(fine, coarse_config)
        fine_path = reference_path(fine_config, fine)
        medium_path = reference_path(medium_config, medium)
        coarse_path = reference_path(coarse_config, coarse)
        push!(samples, fine_path.factor_integrated_variance[1, 2])
        push!(coarse_error, abs(coarse_path.market_log_prices[end] - fine_path.market_log_prices[end]))
        push!(medium_error, abs(medium_path.market_log_prices[end] - fine_path.market_log_prices[end]))
        if seed == 1
            @test sum(coarse.factor_return_increments; dims = 2) ≈ sum(fine.factor_return_increments; dims = 2)
            @test sum(coarse.factor_variance_increments; dims = 2) ≈ sum(fine.factor_variance_increments; dims = 2)
            @test coarse.events === fine.events
        end
    end
    average = sum(samples) / length(samples)
    standard_error = sqrt(sum((sample - average)^2 for sample in samples) / (length(samples) - 1) / length(samples))
    channel = fine_config.fundamentals.factors[1].variance
    expected = conditional_integrated_variance(channel, channel.initial_variance, jump_variance_rate(fine_config.fundamentals))
    @test abs(average - expected) < 5standard_error + 0.01expected
    @test sum(medium_error) < sum(coarse_error)
    println("IV moment check mean=", average, " analytic=", expected, " standard_error=", standard_error)
    println("Coupled mean absolute market errors coarse=", sum(coarse_error) / 600, " medium=", sum(medium_error) / 600)
end

@testset "Informed window skips past and zero-mark events" begin
    config = dgp_fixture(periods = 20)
    events = [MarketEvent(1, 1.0, 1, 1, 0.01), MarketEvent(2, 10.0, 1, 0, 0.0),
        MarketEvent(3, 10.0, -1, 2, -0.02), MarketEvent(4, 10.5, 1, 0, 0.0),
        MarketEvent(5, 11.0, 1, 3, 0.03), MarketEvent(6, 11.0, -1, 2, -0.02)]
    path = reference_path(config, draw_primitives(Xoshiro(1), config; events))
    @test informed_jump_signal(path, 9, 1).next_jump == -0.02
    @test informed_jump_signal(path, 9, 1).event_time == 10.0
    @test informed_jump_signal(path, 10, 1).next_jump == 0.03
    @test informed_jump_signal(path, 10, 1).event_time == 11.0
    @test informed_jump_signal(path, 10, 0).jump_time == 0
    @test informed_jump_signal(path, 11, 20).jump_time == 0
    @test informed_jump_signal(path, 20, 20).jump_time == 0
end

@testset "Runtime information excludes latent DGP states" begin
    config = dgp_fixture()
    draws = draw_primitives(Xoshiro(config.seed), config)
    path = reference_path(config, draws)
    agents = baseline_agents(config)
    market = initialize_market(config, agents.agents)
    context = TradingContext(market, config, path, draws, [OrderBook(index) for index in 1:4], 0)
    arbitrageur = only(agent for agent in agents.agents if agent isa Arbitrageur)
    observation = agent_context(context, arbitrageur)
    @test observation.information === nothing
    @test propertynames(observation.config) == (:hedge_ratios,)
    @test observation.config.hedge_ratios == Tuple(pair.hedge_ratio for pair in config.pairs)
    @test !hasproperty(observation, :path) && !hasproperty(observation, :draws)
    dealer = agent_context(context, first(agents.dealers))
    @test propertynames(dealer.information) == (:reference_price,)
    @test dealer.information.reference_price == path.reference_prices[1, 1]
    @test dealer.config === nothing
    @test fieldnames(AgentContext) == (:market, :config, :books, :information, :time)
end
