using TOML
settings = TOML.parsefile(joinpath(pwd(), "configs", "baseline.toml"))
settings["run"]["periods"] = 3
settings["time"]["reporting_horizon_ticks"] = 1440.0
open(joinpath(@__DIR__, "short_source.toml"), "w") do io
    TOML.print(io, settings)
end
