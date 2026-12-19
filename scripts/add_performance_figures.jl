# Add only the two performance PNGs from an already-exported run; do not regenerate prices or trading.
import Pkg
project_root = dirname(@__DIR__)
Pkg.activate(project_root;io=devnull)
if !isdefined(@__MODULE__,:FinalProject)
    include(joinpath(project_root,"src/main/FinalProject.jl"))
end
using .FinalProject
ENV["GKSwstype"]="100"
using Plots
if !isdefined(@__MODULE__,:write_performance_figures)
    include(joinpath(@__DIR__,"write_performance_figures.jl"))
end

# Stream the CSV dialect used by write_outputs, including quoted commas, quotes and embedded newlines.
function foreach_report_csv(consume, file::AbstractString)
    open(file,"r") do io
        fields, buffer, quoted = String[], IOBuffer(), false
        header = Dict{String,Int}()
        function complete_row!()
            push!(fields,String(take!(buffer)))
            if isempty(header)
                for (index,name) in enumerate(fields)
                    header[name]=index
                end
            else
                length(fields)==length(header) || throw(ArgumentError("malformed row in $file"))
                consume(fields,header)
            end
            empty!(fields)
        end
        while !eof(io)
            char=read(io,Char)
            if char=='"'
                if quoted && !eof(io) && peek(io,UInt8)==UInt8('"')
                    read(io,Char)
                    print(buffer,'"')
                else
                    quoted=!quoted
                end
            elseif char==',' && !quoted
                push!(fields,String(take!(buffer)))
            elseif char in ('\n','\r') && !quoted
                char=='\r' && !eof(io) && peek(io,UInt8)==UInt8('\n') && read(io,Char)
                complete_row!()
            else
                print(buffer,char)
            end
        end
        quoted && throw(ArgumentError("unterminated quoted field in $file"))
        (!isempty(fields) || position(buffer)>0) && complete_row!()
    end
    return nothing
end

# Load only existing reporting inputs. The terminal limit comes from its accounting export, not a policy guess.
function read_performance_inputs(directory::AbstractString)
    config=load_config(joinpath(directory,"config.toml"))
    n, columns = length(config.dealers),config.periods+1
    references=fill(NaN,n,columns)
    quotes=fill(FinalProject.Quote(NaN,NaN),n,columns)
    limits=Dict{Symbol,Union{Nothing,Float64}}()
    foreach_report_csv(joinpath(directory,"data/account_constraints_terminal.csv")) do fields, header
        raw=fields[header["limit"]]
        limits[Symbol(fields[header["account"]])]=raw=="unlimited" ? nothing : parse(Float64,raw)
    end
    accounts=NamedTuple[]
    foreach_report_csv(joinpath(directory,"data/accounts_terminal.csv")) do fields, header
        id=Symbol(fields[header["account"]])
        inventory=[parse(Float64,fields[header["asset_$asset"]]) for asset in 1:n]
        push!(accounts,(id=id,cash=parse(Float64,fields[header["cash"]]),inventory=inventory,limit=limits[id]))
    end
    foreach_report_csv(joinpath(directory,"data/reference_prices.csv")) do fields, header
        asset,time=parse(Int,fields[header["asset"]]),parse(Int,fields[header["time"]])
        references[asset,time+1]=parse(Float64,fields[header["reference_price"]])
    end
    foreach_report_csv(joinpath(directory,"data/public_quotes.csv")) do fields, header
        asset,time=parse(Int,fields[header["asset"]]),parse(Int,fields[header["time"]])
        quotes[asset,time+1]=FinalProject.Quote(parse(Float64,fields[header["executable_bid"]]),parse(Float64,fields[header["executable_ask"]]))
    end
    fills=typeof((time=0,asset=1,quantity=0.0,price=0.0,buyer=:a,seller=:b,buyer_fee=0.0,seller_fee=0.0))[]
    foreach_report_csv(joinpath(directory,"data/fill_ledger.csv")) do fields, header
        push!(fills,(time=parse(Int,fields[header["time"]]),asset=parse(Int,fields[header["asset"]]),
            quantity=parse(Float64,fields[header["quantity"]]),price=parse(Float64,fields[header["price"]]),
            buyer=Symbol(fields[header["buyer"]]),seller=Symbol(fields[header["seller"]]),
            buyer_fee=parse(Float64,fields[header["buyer_fee"]]),seller_fee=parse(Float64,fields[header["seller_fee"]])))
    end
    return (config=config,reference_prices=references,quotes=quotes,accounts=accounts,fills=fills)
end

# Direct execution defaults to the current baseline output folder and writes no CSV/config changes.
if abspath(PROGRAM_FILE)==@__FILE__
    length(ARGS)<=1 || throw(ArgumentError("expected one existing output directory"))
    directory=isempty(ARGS) ? joinpath(project_root,"outputs/garch_ito_baseline") : abspath(only(ARGS))
    println("Reading saved accounting and price reports..."); flush(stdout)
    inputs=read_performance_inputs(directory)
    println("Writing agent and asset performance figures..."); flush(stdout)
    # Paired exports should keep the same comparison when figures are refreshed from disk.
    other_dir = joinpath(directory,"without_arbitrageur")
    compare = inputs.config.arbitrageur.enabled && isfile(joinpath(other_dir,"config.toml"))
    if compare
        expected = FinalProject.TOML.parsefile(joinpath(directory,"config.toml"))
        get!(expected,"arbitrageur",Dict{String,Any}())["enabled"] = false
        expected == FinalProject.TOML.parsefile(joinpath(other_dir,"config.toml")) ||
            error("Saved market configurations differ beyond arbitrageur participation")
        other = read_performance_inputs(other_dir)
        inputs.reference_prices == other.reference_prices || error("Saved reference paths differ")
        include(joinpath(@__DIR__,"comparison_figure.jl"))
        inactive_assets = FinalProject.asset_performance_metrics(other.quotes,other.reference_prices)
    end
    plotted = write_performance_figures(joinpath(directory,"figures"),inputs.reference_prices,inputs.quotes,inputs.accounts,inputs.fills;
        quantity_tick=inputs.config.quantity_tick)
    compare && write_comparison_figure(joinpath(directory,"figures"),inactive_assets,plotted.assets)
    println("Wrote agent_performance.png and asset_performance.png to ",joinpath(directory,"figures"))
end
