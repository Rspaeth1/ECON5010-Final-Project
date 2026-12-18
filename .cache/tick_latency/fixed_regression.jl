using Random, TOML, Test
include(joinpath(pwd(),"src/main/FinalProject.jl"))
module BeforeTickLatency
    include(joinpath(@__DIR__,"before/src/main/FinalProject.jl"))
end
const New=FinalProject
const Old=BeforeTickLatency.FinalProject
function plain(value)
    value isa Union{Number,Symbol,AbstractString,Nothing} && return value
    value isa Tuple && return map(plain,value)
    value isa AbstractArray && return eltype(value)<:Number ? copy(value) : map(plain,value)
    names=fieldnames(typeof(value))
    return NamedTuple{names}(map(name->plain(getfield(value,name)),names))
end
@testset "Independent fixed-mode regression against immediately previous source" begin
    for name in ("baseline.toml","single_pair.toml","retention.toml"), seed in (7,19,5010)
        settings=TOML.parsefile(joinpath(@__DIR__,"before/configs",name))
        settings["run"]["periods"]=10
        settings["run"]["seed"]=seed
        settings["latency"]["mode"]="fixed"
        old,new=Old.load_config(settings),New.load_config(settings)
        old_draws,new_draws=Old.draw_primitives(Xoshiro(seed),old),New.draw_primitives(Xoshiro(seed),new)
        old_path,new_path=Old.reference_path(old,old_draws),New.reference_path(new,new_draws)
        @test isequal(plain(old_path),plain(new_path))
        old_run,new_run=Old.simulate(old,old_path),New.simulate(new,new_path)
        for field in (:closing_quotes,:indicative_midpoints,:bid_quantities,:ask_quantities,
            :indication_boundary_adjusted,:dealer_inventory,:venue_cash,:fills,:fill_count,
            :accounts,:latency_schedule,:terminal_orders,:policies)
            before,after=plain(getfield(old_run,field)),plain(getfield(new_run,field))
            # Loading the old source inside a comparison module only changes qualified type labels.
            if field===:policies
                before=[merge(policy,(policy=replace(policy.policy,
                    "Main.BeforeTickLatency.FinalProject."=>"Main.FinalProject."),)) for policy in before]
            end
            @test isequal(before,after)
        end
    end
end
