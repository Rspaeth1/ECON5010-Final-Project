# A public statistical law contains no realized customer signal, future draw or RNG state.
struct LiquidityDemandStatistics
    arrival_probability::Float64
    buy_probability::Float64
    rate::Float64
    observation_std::Float64
    valuation_model::Symbol
    quantities::Tuple{Vararg{Int}}
    probabilities::Tuple{Vararg{Float64}}
    quantity_tick::Float64
end
function liquidity_demand_statistics(config::RunConfig)
    ticks=Tuple(liquidity_size_ticks(config.flow,config.quantity_tick))
    probabilities=config.flow.liquidity_volume_distribution===:uniform ? fill(1/length(ticks),length(ticks)) :
        config.flow.liquidity_volume_weights ./ sum(config.flow.liquidity_volume_weights)
    return LiquidityDemandStatistics(config.flow.liquidity_probability,config.flow.liquidity_buy_probability,
        inv(config.flow.liquidity_tolerance_mean),config.flow.observation_std,config.flow.valuation_model,
        ticks,Tuple(probabilities),config.quantity_tick)
end

# Side is the specialist's resting side. Valuation is a latent-price scenario, not the customer's realized signal.
function eligible_demand_probability(law::LiquidityDemandStatistics,side::Int,price::Float64,valuation::Float64)
    isfinite(price) && isfinite(valuation) && price>0 && valuation>0 || return 0.0
    direction=side>0 ? 1-law.buy_probability : law.buy_probability
    c=side>0 ? log(valuation/price) : log(price/valuation)
    return law.arrival_probability*direction*liquidity_survival(c,law.observation_std,law.rate)
end
