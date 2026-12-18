using Random, TOML, Test
include(joinpath(pwd(),"src/main/FinalProject.jl"))
using .FinalProject
module BeforeRefactor
    include(joinpath(@__DIR__,"before/src/main/FinalProject.jl"))
end
function plain(value)
    value isa Union{Number,Symbol,AbstractString,Nothing} && return value
    value isa Tuple && return map(plain,value)
    value isa AbstractArray && return eltype(value)<:Number ? copy(value) : map(plain,value)
    names=fieldnames(typeof(value))
    return NamedTuple{names}(map(name->plain(getfield(value,name)),names))
end
@testset "Independent pre-refactor DGP comparison" begin
    for name in ("baseline.toml","single_pair.toml","retention.toml")
        old_config=BeforeRefactor.FinalProject.load_config(joinpath(@__DIR__,"before/configs",name))
        config=load_config(joinpath(pwd(),"configs",name))
        old_draws=BeforeRefactor.FinalProject.draw_primitives(Xoshiro(old_config.seed),old_config)
        draws=draw_primitives(Xoshiro(config.seed),config)
        for field in (:seed,:mesh,:events,:retention_marks,:factor_return_increments,:factor_variance_increments,:residual_increments)
            @test isequal(plain(getfield(old_draws,field)),plain(getfield(draws,field)))
        end
        old_path=BeforeRefactor.FinalProject.reference_path(old_config,old_draws;retain_trace=true)
        path=reference_path(config,draws;retain_trace=true)
        for field in fieldnames(typeof(old_path))
            @test isequal(plain(getfield(old_path,field)),plain(getfield(path,field)))
        end
        println(name,": ",config.periods," ticks; all primitive DGP inputs, public states, events, IV and full trace identical")
    end
end
