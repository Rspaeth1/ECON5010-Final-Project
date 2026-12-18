# A participant's policy supplies requests through the executor's callbacks.
abstract type TradingAgent end

# Runtime policies receive their authorized information without future DGP drivers or latent paths.
struct AgentContext{C,B,I}
    market::Market
    config::C
    books::B
    information::I
    time::Int
end

# A policy receives no private DGP information unless its own interface specifies it.
agent_information(::TradingAgent, context) = nothing

# The generic cross-asset interface supplies fixed hedge ratios without latent DGP settings.
agent_settings(::TradingAgent, config) = (hedge_ratios = Tuple(hedge_ratio(pair) for pair in config.pairs),)

# A policy may supply an opening request or wait for its first ranked turn.
opening_order(::TradingAgent, context) = nothing

# The default turn visits its assigned assets in order.
agent_turn_state(::TradingAgent, context) = 1

# Return the next order request and the position at which the policy should resume.
function next_agent_order(agent::TradingAgent, context, assets, cursor::Int)
    for index in cursor:length(assets)
        asset = assets[index]
        order = agent_order(agent, context, asset)
        isnothing(order) || return (AgentOrder(asset, order), index + 1)
    end
    return nothing
end

# A stateful policy may use the result to update its own state.
record_order_result!(::TradingAgent, context, request, cursor, result) = nothing

# An order request names the asset whose book should receive it.
struct AgentOrder{O}
    asset::Int  # Asset whose book should receive this request
    order::O  # Instruction chosen by the agent
end

# A request to cancel this account's orders on one book and submit new limits.
struct ReplaceOrders{O}
    orders::O  # New limit orders in the policy's chosen submission order
end

# Send the cancellation first, then route each replacement limit to the matching engine.
function submit_order!(market::Market, account::Account, time::Int,
                       order::ReplaceOrders, book::LiveOrderBook)
    cancel_limit_orders!(book, market, account)
    for limit in order.orders
        submit_order!(market, account, time, limit, book)
    end
    return nothing
end

# Give the policy an owner-filtered market view alongside the shared run inputs.
function agent_context(context, agent::TradingAgent)
    books = AgentBooks(context.books, agent.account.id)
    return AgentContext(context.market, agent_settings(agent, context.config), books,
        agent_information(agent, context), context.time)
end

# Ask each policy for one instruction at a time so later decisions see any new fills.
function execute_agent_turn!(agent, context, assets, cursor = nothing)
    policy_context = agent_context(context, agent)
    isnothing(cursor) && (cursor = agent_turn_state(agent, policy_context))
    while true
        decision = next_agent_order(agent, policy_context, assets, cursor)
        isnothing(decision) && return
        request, cursor = decision
        result = submit_order!(context.market, agent.account, context.time,
            request.order, context.books[request.asset])
        record_order_result!(agent, policy_context, request, cursor, result)
    end
end

# Opening orders follow the same route as ranked orders.
function execute_opening_turn!(agent, context)
    request = opening_order(agent, agent_context(context, agent))
    isnothing(request) && return
    return submit_order!(context.market, agent.account, context.time, request.order, context.books[request.asset])
end

# Run turns in rank order so each one sees the book left by the previous turns.
function execute_ranked_turns!(turns, context)
    for rank in turns, turn in rank
        execute_agent_turn!(turn.agent, context, turn.assets)
    end
    return
end

