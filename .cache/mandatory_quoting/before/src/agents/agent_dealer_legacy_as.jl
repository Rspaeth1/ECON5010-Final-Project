# Isolated legacy benchmark. The active dynamic policy never uses these prices as a fallback.
struct LegacyASObservation
    estimated_price::Float64
    inventory::Float64
end
function legacy_as_quote(spec::DealerSpec,obs::LegacyASObservation,horizon::Float64)::Quote
    all(isfinite,(spec.gamma,spec.sigma,spec.k,horizon,obs.estimated_price,obs.inventory)) &&
        spec.gamma>0 && spec.sigma>=0 && spec.k>0 && horizon>=0 || throw(ArgumentError("invalid legacy AS inputs"))
    kappa=spec.gamma*spec.sigma^2*horizon
    reservation=obs.estimated_price-kappa*obs.inventory
    half=kappa/2+log1p(spec.gamma/spec.k)/spec.gamma
    return Quote(reservation-half,reservation+half)
end
function legacy_dealer_plan(agent,context::AgentContext)
    actions=feasible_actions(context.own)
    asset=agent.asset
    quotes=legacy_as_quote(agent.spec,LegacyASObservation(exp(agent.belief.log_price),
        actions.inventory[asset]*actions.quantity_tick),agent.horizon)
    fee=max(context.fees.maker_rate,context.fees.taker_rate)
    bid=fee_adjusted_limit_price(quotes.bid,1,fee,context.books[asset].price_tick)
    ask=fee_adjusted_limit_price(quotes.ask,-1,fee,context.books[asset].price_tick)
    !isnothing(bid) && !isnothing(ask) && bid>=ask && (bid=nothing)
    return materialize_plan(agent.id,reconcile_sides(context,asset,isnothing(bid) ? 0 : agent.problem.quote_ticks,
        isnothing(ask) ? 0 : agent.problem.quote_ticks,bid,ask,GTC()))
end
