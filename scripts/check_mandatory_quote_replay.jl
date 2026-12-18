# Verify saved controls against the live exchange without repeating expensive Bellman solves.
# This separate process checks every cutoff, close, fill and terminal account; it does not change a policy file.
using Serialization,TOML,SHA
include(joinpath(@__DIR__,"..","src","main","FinalProject.jl"))
const F=FinalProject
const root=abspath(isempty(ARGS) ? joinpath(@__DIR__,"..","outputs","mandatory_quoting_comparison","one_pair") : ARGS[1])
const common_file=abspath(length(ARGS)<2 ? joinpath(@__DIR__,"..",".cache","mandatory_quoting","one_pair","common_inputs.bin") : ARGS[2])
const recorded=deserialize(joinpath(root,"revised","data","comparison.bin"))
const field_index=Dict(name=>i for (i,name) in enumerate(recorded["decision_fields"]))
const cutoffs_checked=Ref(0)

# Only the numerical controls are replayed. Beliefs, retention, other agents, ranks and exchange operations run normally.
function replay_dealer_plan(agent::F.Dealer,context::F.AgentContext)
    external=F.observed_book(context,agent.asset)
    isempty(F.visible_orders(external,1)) && isempty(F.visible_orders(external,-1)) ||
        error("external resting liquidity at cutoff $(context.time), asset $(agent.asset)")
    cutoffs_checked[]+=1
    F.update_dealer_belief!(agent.belief,agent.problem,context,agent.asset)
    values=view(recorded["decisions"],:,agent.asset,context.time+1)
    context.own.inventory[agent.asset]*agent.problem.quantity_tick==values[field_index[:inventory]] ||
        error("cutoff inventory diverged")
    bid,ask=values[field_index[:bid]],values[field_index[:ask]]
    midpoint=isfinite(agent.belief.own_midpoint) ? agent.belief.own_midpoint : exp(agent.belief.log_price)
    retention=F.dealer_order_probabilities(context,agent.problem,agent.asset,agent.belief.deviation,midpoint)
    conflicts=(values[field_index[:bid_threshold_conflict]]==1.0,values[field_index[:ask_threshold_conflict]]==1.0)
    messages,_=F.dealer_reconcile(context,agent.problem,agent.asset,isfinite(bid) ? bid : nothing,
        isfinite(ask) ? ask : nothing,agent.belief.deviation,midpoint,retention;threshold_conflicts=conflicts)
    return F.materialize_plan(agent.id,messages)
end

# Closing publications are recorded controls too; they never route an exchange message.
function replay_dealer_indication(agent::F.Dealer)
    return (midpoint=recorded["indications"][agent.asset,agent.belief.time+1],boundary_adjusted=false)
end

# Exact equality checks include missing BBO sides and all realized fee roles.
function replay_steps!(runtime)
    elapsed=@elapsed while runtime.next_tick<=runtime.config.periods
        column=runtime.next_tick+1
        F.step!(runtime)
        for asset in eachindex(runtime.dealers)
            account=F.market_account(runtime.market,runtime.dealers[asset].id)
            @assert account.inventory[asset]*account.quantity_tick==recorded["inventory"][asset,column]
            touch=F.best_bid_ask(runtime.books[asset])
            @assert isequal(touch.bid,recorded["bid"][asset,column])
            @assert isequal(touch.ask,recorded["ask"][asset,column])
        end
    end
    fills=[NamedTuple{fieldnames(typeof(fill))}(Tuple(getfield(fill,name) for name in fieldnames(typeof(fill)))) for fill in runtime.market.fills]
    @assert fills==recorded["fills"]
    for account in F.account_snapshots(runtime.market)
        old=only(row for row in recorded["accounts"] if row.id==account.id)
        for name in fieldnames(typeof(account))
            @assert isequal(getfield(account,name),getproperty(old,name))
        end
    end
    open(joinpath(root,"execution_replay.txt"),"w") do io
        println(io,"All ",runtime.config.periods+1," public closes, ",length(fills)," fills and all terminal account fields match exactly.")
        println(io,"Checked ",cutoffs_checked[]," specialist cutoffs: no external resting orders.")
        println(io,"The final external-queue candidate refinement is therefore inactive on this baseline; its separate one-sided-book tests cover the active branch.")
        println(io,"Only saved numerical controls/publications were replayed. Beliefs, GTC reconciliation, other agents, latency, matching and accounting ran normally.")
        println(io,"Replay seconds=",elapsed)
    end
    println(read(joinpath(root,"execution_replay.txt"),String))
end

function check_recorded_execution()
    bytes2hex(sha256(read(common_file)))==recorded["input_hash"] || error("replay input changed")
    common=deserialize(common_file);config=F.load_config(TOML.parse(recorded["config_text"]))
    # Bootstrap uses the actual optimizer on its shared empty book before replay adapters are installed.
    runtime=F.prepare_run(config,common.path,common.flow;collection=:light)
    runtime.market.record_ledger=true
    @eval F begin
        agent_plan(agent::Dealer,context::AgentContext)=Main.replay_dealer_plan(agent,context)
        dealer_indication(agent::Dealer,inventory_ticks::Int,quantity_tick::Float64,price_tick::Float64)=Main.replay_dealer_indication(agent)
    end
    Base.invokelatest(replay_steps!,runtime)
end
check_recorded_execution()
