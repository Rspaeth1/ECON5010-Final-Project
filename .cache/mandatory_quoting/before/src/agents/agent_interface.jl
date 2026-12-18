# Policies receive immutable public/own values, never an account, Market, raw book, or full DGP path.
abstract type TradingAgent end
agent_id(agent::TradingAgent) = agent.id
agent_assets(::TradingAgent, n_assets::Int) = Base.OneTo(n_assets)
agent_limit(agent::TradingAgent) = throw(ArgumentError("declare an inventory bound for $(agent_id(agent))"))

# Private accepted-order state is copied only for its owner at the observation cutoff.
struct OwnOrder
    id::Int
    asset::Int
    side::Int
    price::Union{Nothing,Float64}
    quantity::Int
    time::Int
    rank::Int
    sequence::Int
    expiry::Union{Nothing,Tuple{Int,Int}}
    kind::Symbol
    tif::TimeInForce
    resting_priority::Union{Nothing,NTuple{3,Int}}
end
struct OwnState
    id::Symbol
    cash::Float64
    inventory::Tuple{Vararg{Int}}
    buys::Tuple{Vararg{Int}}
    sells::Tuple{Vararg{Int}}
    limit::Union{Nothing,Int}
    quantity_tick::Float64
    orders::Tuple{Vararg{OwnOrder}}
end

# The signal reveals one exact nonzero event and its actual post-event asset midpoints only.
struct ShockSignal
    time::Int
    event_id::Int
    event_time::Float64
    jump_time::Int
    midpoints::Tuple{Vararg{Float64}}
end


struct AgentContext{I}
    time::Int
    books::Tuple{Vararg{BookView}}
    own::OwnState
    fees::FeeSchedule
    information::I
    published_midpoints::Tuple{Vararg{Float64}}
end

# Construct owner-filtered views once while sharing the immutable public snapshot across participants.
function AgentContext(time::Int, books::Tuple{Vararg{PublicBook}}, own::OwnState, fees::FeeSchedule, information, midpoints::Tuple)
    # IDs are venue-unique, so one immutable owner-ID tuple can filter every asset's snapshot.
    own_ids = Tuple(order.id for order in own.orders)
    visible = Tuple(book_view(book, own_ids) for book in books)
    return AgentContext(time, visible, own, fees, information, midpoints)
end

# A full plan is materialized at the cutoff; messages contain only immutable request values.
struct OrderPlan
    owner::Symbol
    messages::Tuple{Vararg{ExchangeMessage}}
end
OrderPlan(owner::Symbol) = OrderPlan(owner, ())
agent_plan(agent::TradingAgent, context::AgentContext) = OrderPlan(agent_id(agent))
bootstrap_plan(agent::TradingAgent, context::AgentContext) = OrderPlan(agent_id(agent))
policy_label(agent::TradingAgent) = string(typeof(agent))

# Both bootstrap and ordinary plans must belong to this policy and stay inside its assigned universe.
function validate_plan_routing(agent::TradingAgent, plan::OrderPlan, n_assets::Int)
    plan.owner === agent_id(agent) || throw(ArgumentError("policy returned another owner's plan"))
    allowed = agent_assets(agent, n_assets)
    all(message -> 1 <= message.asset <= n_assets && message.asset in allowed, plan.messages) ||
        throw(ArgumentError("plan requests an unassigned asset"))
    return nothing
end

# Return owner-filtered public data using only frozen order IDs and frozen public tuples.
function observed_book(context::AgentContext, asset::Int; include_own::Bool = false)
    visible = context.books[asset]
    return include_own ? book_view(visible.book; include_own = true) : visible
end
