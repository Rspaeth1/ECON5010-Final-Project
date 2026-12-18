using TOML
include(joinpath(@__DIR__, "..", "..", "src", "main", "FinalProject.jl"))
using .FinalProject
root = normpath(joinpath(@__DIR__, "..", ".."))
for filename in ("baseline.toml", "single_pair.toml", "retention.toml")
    file = joinpath(root, "configs", filename)
    text = read(file, String)
    source = TOML.parse(text)
    haskey(source, "time") && error("already migrated: $file")
    @assert text == read(joinpath(@__DIR__, "before", "configs", filename), String)
    migrated = rebase_settings(source, 525600.0)
    output = IOBuffer()
    print(output, "# Source horizon units preserve the previous per-tick model; these are not calibrated annual values.\n[time]\ntick_duration_seconds = 60.0\nparameter_horizon_ticks = 525600.0\nreporting_horizon_ticks = 525600.0\n\n")
    scope = :none
    factor = pair = 0
    for line in eachline(IOBuffer(text); keep = true)
        stripped = strip(line)
        if startswith(stripped, "[")
            scope = stripped == "[fundamentals]" ? :market : stripped == "[[fundamentals.factors]]" ? :factor : stripped == "[[pairs]]" ? :pair : :none
            scope === :factor && (factor += 1)
            scope === :pair && (pair += 1)
        end
        matched = match(r"^(\s*)([A-Za-z_][A-Za-z0-9_]*)(\s*=\s*)([^#\r\n]*?)([ \t]*(?:#[^\r\n]*)?)(\r?\n)?$", line)
        if !isnothing(matched) && any(entry -> entry.scope === scope && entry.field == matched[2], FinalProject.DGP_HORIZON_FIELDS)
            table = scope === :market ? migrated["fundamentals"] : scope === :factor ? migrated["fundamentals"]["factors"][factor] : migrated["pairs"][pair]
            line = matched[1] * matched[2] * matched[3] * repr(table[matched[2]]) * matched[5] * something(matched[6], "")
        end
        print(output, line)
    end
    write(file, take!(output))
    @assert load_config(file).periods == source["run"]["periods"]
    println("Migrated ", filename)
end
file = joinpath(root, "configs", "sensitivity.toml")
source = read(file, String)
@assert source == read(joinpath(@__DIR__, "before", "configs", "sensitivity.toml"), String)
settings = TOML.parse(source)
old = TOML.parsefile(joinpath(@__DIR__, "before", "configs", "baseline.toml"))
for axis in settings["sweep"]
    axis["parameter"] == "pairs.1.correction_1" || continue
    values = map(axis["values"]) do value
        changed = deepcopy(old)
        changed["pairs"][1]["correction_1"] = value
        rebase_settings(changed, 525600.0)["pairs"][1]["correction_1"]
    end
    global source = replace(source, "values = [0.02, 0.06]" => "values = " * repr(values))
end
write(file, "# Dimensional sweep values use the base config's raw 525600-tick source horizon.\n# Rebase these axes when changing the input horizon; reporting-only changes need no rebase.\n" * source)
