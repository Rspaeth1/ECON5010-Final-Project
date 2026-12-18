using Random, TOML, Test
module Before
    include(joinpath(pwd(), ".cache", "exchange_fees", "before", "src", "FinalProject.jl"))
end
include(joinpath(pwd(), "src", "FinalProject.jl"))

# Compare equivalent values across the isolated module types used by the two implementations.
function same_content(before, after)
    if before isa AbstractArray
        axes(before) == axes(after) || return false
        return eltype(before) === eltype(after) && isbitstype(eltype(before)) ? isequal(before, after) :
            all(same_content(before[index], after[index]) for index in eachindex(before))
    elseif before isa Number || before isa Symbol || before === nothing
        return isequal(before, after)
    else
        fieldnames(typeof(before)) == fieldnames(typeof(after)) || return false
        return all(same_content(getfield(before, field), getfield(after, field)) for field in fieldnames(typeof(before)))
    end
end

# Remove fees on both sides to isolate the infrastructure/helper refactor from the intended fee-policy change.
function paired_configs(periods)
    original = TOML.parsefile(joinpath(pwd(), ".cache", "exchange_fees", "before", "configs", "baseline.toml"))
    current = TOML.parsefile(joinpath(pwd(), "configs", "baseline.toml"))
    original["run"]["periods"] = current["run"]["periods"] = periods
    original["dealer"]["fee"] = 0.0
    for key in ("liquidity_fee", "informed_fee", "arbitrageur_fee")
        original["flow"][key] = 0.0
    end
    current["exchange"] = Dict("maker_fee_rate" => 0.0, "taker_fee_rate" => 0.0)
    return mktemp() do file, io
        TOML.print(io, original)
        close(io)
        before = Before.FinalProject.load_config(file)
        open(file, "w") do output
            TOML.print(output, current)
        end
        return before, FinalProject.load_config(file)
    end
end

function compare_run(periods)
    original, current = paired_configs(periods)
    old_draws = Before.FinalProject.draw_primitives(Xoshiro(original.seed), original)
    new_draws = FinalProject.draw_primitives(Xoshiro(current.seed), current)
    @test same_content(old_draws, new_draws)
    old_path = Before.FinalProject.reference_path(original, old_draws)
    new_path = FinalProject.reference_path(current, new_draws)
    @test same_content(old_path, new_path)
    before = @timed Before.FinalProject.simulate(original, old_path, old_draws)
    after = @timed FinalProject.simulate(current, new_path, new_draws)
    @test same_content(before.value, after.value)
    println("Exact zero-fee replay: ", periods, " ticks, ", length(after.value.fills), " fills")
    println("Before/after agent seconds: ", before.time, " / ", after.time)
    return current, new_draws, new_path
end

@testset "Original versus revised exchange with identical zero fees" begin
    compare_run(60)
    current, draws, path = compare_run(43200)
    config = FinalProject.load_config(joinpath(pwd(), "configs", "baseline.toml"))
    GC.gc()
    result = @timed FinalProject.simulate(config, path, draws)
    @test sum(account.cash for account in result.value.accounts) ≈ 0 atol = 1e-7
    @test all(iszero, sum(account.inventory for account in result.value.accounts))
    @test last(result.value.venue_cash) ≈ sum(fill.buyer_fee + fill.seller_fee for fill in result.value.fills)
    @test all(fill.buyer != fill.seller for fill in result.value.fills)
    @test path.trace === nothing
    open(joinpath(pwd(), ".cache", "exchange_fees", "measurements.toml"), "w") do io
        TOML.print(io, Dict("ticks" => config.periods, "default_fee_fills" => length(result.value.fills),
            "agent_seconds" => result.time, "allocated_bytes" => result.bytes,
            "venue_fees" => last(result.value.venue_cash), "reference_retained_bytes" => Base.summarysize(path)))
    end
    println("Default rates: ", length(result.value.fills), " fills in ", result.time, " seconds; venue fees ", last(result.value.venue_cash))
end
