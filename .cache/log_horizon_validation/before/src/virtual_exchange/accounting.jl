# All participants pay the same notional rates; liquidity role is determined by each execution.
struct FeeSchedule
    maker_rate::Float64  # Fraction of notional paid by an order already resting on the book
    taker_rate::Float64  # Fraction paid by an arriving order that consumes resting liquidity

    function FeeSchedule(maker_rate::Real = 0.0005, taker_rate::Real = 0.001)
        all(rate -> !(rate isa Bool) && isfinite(rate) && rate >= 0, (maker_rate, taker_rate)) ||
            throw(ArgumentError("exchange fee rates must be finite nonnegative numbers"))
        return new(Float64(maker_rate), Float64(taker_rate))
    end
end

# Charge each fill's absolute notional and floor its cash fee to the instrument's price tick.
function execution_fee(rate::Float64, price::Float64, quantity::Float64, price_tick::Float64)
    amount = abs(price) * quantity * rate
    return tick_count(amount, price_tick) * price_tick
end

# Balances and constraints for one participant. Each fill can change cash and inventory.
mutable struct Account
    id::Symbol  # Name used to find this participant in the fill ledger
    cash::Float64  # Balance in cash units after trades and fees
    inventory::Vector{Int}  # Signed holdings in quantity ticks
    limit::Int  # Maximum absolute holding in quantity ticks
    short_collateral::Vector{Float64}  # Cash tied up by each short, including its sale proceeds
    quantity_tick::Float64  # Physical asset units in one quantity tick
    open_bids::Vector{Int}  # Buy capacity committed to resting orders by asset
    open_asks::Vector{Int}  # Sell capacity committed to resting orders by asset
    resting_cash::Float64  # Cash reserved for open orders across the books
end

# Convert inventory, order sizes, and fills from quantity ticks to asset units.
quantity_units(account::Account, ticks::Integer) = Float64(ticks) * account.quantity_tick

# A starting account has no restricted short-sale proceeds.
function Account(id::Symbol, cash::Float64, inventory::Vector{Int}, limit::Int)
    n_assets = length(inventory)
    return Account(id, cash, inventory, limit, zeros(n_assets), 1.0,
        zeros(Int, n_assets), zeros(Int, n_assets), 0.0)
end

# Open a flat account with its starting cash and room to record holdings in all assets.
function Account(id::Symbol, n_assets::Int, limit::Real;
                 starting_cash::Real = 0.0, quantity_tick::Real = 1.0)
    n_assets > 0 || throw(ArgumentError("an account needs at least one asset"))
    isfinite(limit) && limit >= 0 || throw(ArgumentError("the position limit must be finite and nonnegative"))
    cash = Float64(starting_cash)  # Balances are tracked in cash units.
    isfinite(cash) && cash >= 0 || throw(ArgumentError("starting cash must be finite and nonnegative"))
    tick = Float64(quantity_tick)
    limit_ticks = tick_count(limit, tick)
    return Account(id, cash, zeros(Int, n_assets), limit_ticks, zeros(n_assets), tick,
        zeros(Int, n_assets), zeros(Int, n_assets), 0.0)
end

# Record each execution to check prices, fees, and balance changes afterward.
struct Fill
    time::Int  # Simulation timestamp of the trade
    asset::Int  # Asset that changed hands
    side::Int  # +1 for an incoming buy, -1 for an incoming sell
    quantity::Float64  # Physical asset units transferred in this fill
    price::Float64  # Execution price per unit before fees
    buyer::Symbol  # Account that received the asset
    seller::Symbol  # Account that gave up the asset
    buyer_fee::Float64  # Total fee paid by the buyer on the fill
    seller_fee::Float64  # Total fee paid by the seller on the fill
    buyer_before::Float64  # Buyer's holding of this asset before the fill, in asset units
    buyer_after::Float64  # Buyer's holding after the fill
    seller_before::Float64  # Seller's holding of this asset before the fill, in asset units
    seller_after::Float64  # Seller's holding after the fill
end

# Keep the accounts and ledger together so a fill updates both sides and the venue.
mutable struct Market
    accounts::Vector{Account}  # Accounts in the order they were registered
    accounts_by_id::Dict{Symbol,Account}  # Lookup used to settle a resting order
    venue_cash::Float64  # Fees collected from both sides of every fill
    fills::Vector{Fill}  # Private ledger in the order the trades occurred
    unlimited_margin::Bool  # Skip cash and collateral constraints while enforcing position limits
    fees::FeeSchedule  # Venue-wide rates, independent of account identity or strategy

    # Register the same account objects in both the ordered list and the ID lookup.
    function Market(accounts::Vector{Account}, venue_cash::Float64 = 0.0, fills::Vector{Fill} = Fill[];
                    unlimited_margin::Bool = true, fees::FeeSchedule = FeeSchedule())
        accounts_by_id = Dict{Symbol,Account}()
        if !isempty(accounts)
            quantity_tick = first(accounts).quantity_tick
            n_assets = length(first(accounts).inventory)
            isfinite(quantity_tick) && quantity_tick > 0 ||
                throw(ArgumentError("quantity tick must be finite and positive"))
            n_assets > 0 || throw(ArgumentError("market accounts need at least one asset"))
            for account in accounts
                haskey(accounts_by_id, account.id) && throw(ArgumentError("duplicate account ID $(account.id)"))
                account.quantity_tick == quantity_tick ||
                    throw(ArgumentError("market accounts must share the same quantity tick"))
                length(account.inventory) == length(account.short_collateral) ==
                    length(account.open_bids) == length(account.open_asks) == n_assets ||
                    throw(ArgumentError("market accounts must share the same asset count"))
                accounts_by_id[account.id] = account
            end
        end
        return new(copy(accounts), accounts_by_id, venue_cash, fills, unlimited_margin, fees)
    end
end

# Find a participant in the market-wide account registry.
function market_account(market::Market, id::Symbol)
    account = get(market.accounts_by_id, id, nothing)
    isnothing(account) && throw(ArgumentError("no market account named $id"))
    return account
end

# Save an account's balances for inspecting the run afterward.
struct AccountSnapshot
    id::Symbol  # Account name used in the ledger
    cash::Float64  # Balance after the recorded trades and fees
    inventory::Vector{Float64}  # Signed holdings in asset units at that same date
end

# Copy the current balances so later account changes cannot change this record.
function account_snapshots(market::Market)
    accounts = AccountSnapshot[]
    for account in market.accounts
        holdings = [quantity_units(account, ticks) for ticks in account.inventory]
        push!(accounts, AccountSnapshot(account.id, account.cash, holdings))
    end
    # The venue only holds cash from fees, so give it zero holdings in each asset.
    n_assets = isempty(market.accounts) ? 0 : length(first(market.accounts).inventory)
    push!(accounts, AccountSnapshot(:venue, market.venue_cash, zeros(n_assets)))
    return accounts
end

# Keep the account values that can change when trading or replacing quotes on one asset.
struct OrderBalance
    cash::Float64            # Balance across the account after fills and fees
    inventory::Int           # Signed holdings on this book
    collateral::Float64      # Short-sale collateral on this book
    resting_cash::Float64    # Cash reserved by open orders across the account
    bids::Int                # Quantity ticks reserved by bids on this book
    asks::Int                # Quantity ticks reserved by asks on this book
end

# Read the starting values while leaving the account and its vectors in place.
function order_balance(account::Account, asset::Int)
    return OrderBalance(account.cash, account.inventory[asset], account.short_collateral[asset],
        account.resting_cash, account.open_bids[asset], account.open_asks[asset])
end

# Replacing orders frees their same-side capacity while leaving the holding unchanged.
position_room_after_cancel(inventory::Int, side::Int, limit::Int) =
    max(0, Int128(limit) - side * Int128(inventory))

# An account can only reserve as many ticks as its position and pending-order counts can store.
function position_room(account::Account, balance::OrderBalance, side::Int)
    reserved = side > 0 ? balance.bids : balance.asks
    room = max(0, position_room_after_cancel(balance.inventory, side, account.limit) - reserved)
    return Int(min(room, typemax(Int) - reserved))
end

# Fund a firm resting order, including its rounded maker fee on all remaining quantity.
# Flooring the whole remaining fee covers any later partition into smaller rounded fill fees.
function resting_order_cash(market::Market, account::Account, side::Int, price::Float64,
                            units::Int, price_tick::Float64)
    market.unlimited_margin && return 0.0
    quantity = quantity_units(account, units)
    per_unit = side > 0 ? price : abs(price) + max(price, 0.0) - price
    fee = execution_fee(market.fees.maker_rate, price, quantity, price_tick)
    return max(0.0, per_unit * quantity) + fee
end

# Change the order reservations on this asset and clear rounding residue when the final order leaves.
function reserve_balance(account::Account, asset::Int, balance::OrderBalance, side::Int, change::Int,
                         cash_change::Float64)
    bids = balance.bids + (side > 0 ? change : 0)
    asks = balance.asks + (side > 0 ? 0 : change)
    cash = balance.resting_cash
    if !iszero(cash_change) || !iszero(cash)
        cash = max(0.0, cash + cash_change)
        if change < 0 && iszero(bids) && iszero(asks)
            other_orders = any(eachindex(account.open_bids)) do index
                index != asset && !(iszero(account.open_bids[index]) && iszero(account.open_asks[index]))
            end
            other_orders || (cash = 0.0)
        end
    end
    return OrderBalance(balance.cash, balance.inventory, balance.collateral, cash, bids, asks)
end

# Apply the same reservation update to the live account.
function reserve_order_ticks!(account::Account, asset::Int, side::Int, change::Int, cash_change::Float64)
    updated = reserve_balance(account, asset, order_balance(account, asset), side, change, cash_change)
    if side > 0
        account.open_bids[asset] = updated.bids
    else
        account.open_asks[asset] = updated.asks
    end
    account.resting_cash = updated.resting_cash
    return
end

# Reserve new short proceeds and matching cash, or release the average reserve when covering.
function next_short_collateral(account::Account, inventory::Int, reserved::Float64, side::Int,
                                price::Float64, units::Int)
    if side < 0
        opened = max(0, units - max(0, inventory))  # A sale closes longs before opening shorts.
        # At negative prices the short seller pays cash and has no proceeds to reserve.
        return reserved + quantity_units(account, opened) * (max(price, 0.0) + abs(price))
    elseif inventory < 0
        covered = min(units, -inventory)
        return covered == -inventory ? 0.0 : reserved - (reserved / (-inventory)) * covered
    end
    return reserved
end

# Apply the actual fill price and already-calculated execution fee to a scalar balance.
function trade_balance(account::Account, balance::OrderBalance, side::Int, price::Float64,
                       units::Int, funded::Bool, fee::Float64)
    collateral = funded ? next_short_collateral(account, balance.inventory, balance.collateral, side, price, units) :
        balance.collateral
    quantity = quantity_units(account, units)
    cash = balance.cash - (quantity * side * price + fee)
    return OrderBalance(cash, balance.inventory + side * units, collateral, balance.resting_cash,
        balance.bids, balance.asks)
end

# Check that cash still covers collateral and open-order commitments across all assets.
cash_covers_reserves(cash::Float64, reserved::Float64, scale::Float64 = 0.0) =
    isfinite(cash) && isfinite(reserved) && cash >= reserved - 8 * eps(max(abs(cash), reserved, scale))

# Use the full quantity when it fits, or search for the affordable prefix.
function max_funded_ticks(can_fund, requested::Int)
    requested == 0 && return 0
    can_fund(requested) && return requested
    low, high = 0, requested
    while high - low > 1
        middle = low + div(high - low, 2)
        if can_fund(middle)
            low = middle
        else
            high = middle
        end
    end
    return low
end

# Substitute the projected collateral on this asset while summing the live values on other assets.
function total_short_collateral(account::Account, asset::Int, balance::OrderBalance)
    collateral = account.short_collateral
    balance.collateral == collateral[asset] && return sum(collateral)
    return sum(index -> index == asset ? balance.collateral : collateral[index], eachindex(collateral))
end

# Cash already reserved for shorts or resting orders is unavailable to a new posting.
function funded_resting_ticks(market::Market, account::Account, asset::Int, balance::OrderBalance,
                              side::Int, price::Float64, requested::Int, price_tick::Float64)
    reserved = total_short_collateral(account, asset, balance) + balance.resting_cash
    return max_funded_ticks(requested) do ticks
        required = resting_order_cash(market, account, side, price, ticks, price_tick)
        # Cancellation near zero still carries roundoff at the size of the original cash amounts.
        cash_covers_reserves(balance.cash - required, reserved, max(abs(balance.cash), required))
    end
end

# Check a fill against just the balances that move on this asset.
function funded_trade(account::Account, balance::OrderBalance, other_collateral::Float64,
                      side::Int, price::Float64, requested::Int, fee_rate::Float64, price_tick::Float64)
    units = max_funded_ticks(requested) do ticks
        fee = execution_fee(fee_rate, price, quantity_units(account, ticks), price_tick)
        next_balance = trade_balance(account, balance, side, price, ticks, true, fee)
        cash_covers_reserves(next_balance.cash, other_collateral + next_balance.collateral + balance.resting_cash,
            max(abs(balance.cash), abs(price * quantity_units(account, ticks)), fee))
    end
    fee = execution_fee(fee_rate, price, quantity_units(account, units), price_tick)
    updated = iszero(units) ? balance : trade_balance(account, balance, side, price, units, true, fee)
    return (ticks = units, balance = updated)
end

# Apply admitted quantities to cash, inventory, and short collateral.
function settle_trade!(buyer::Account, seller::Account, asset::Int, price::Float64, units::Int,
                       unlimited_margin::Bool, buyer_fee::Float64, seller_fee::Float64)
    funded = !unlimited_margin
    bought = trade_balance(buyer, order_balance(buyer, asset), 1, price, units, funded, buyer_fee)
    sold = trade_balance(seller, order_balance(seller, asset), -1, price, units, funded, seller_fee)
    if funded
        buyer.short_collateral[asset] = bought.collateral
        seller.short_collateral[asset] = sold.collateral
    end
    buyer.cash = bought.cash
    seller.cash = sold.cash
    buyer.inventory[asset] = bought.inventory
    seller.inventory[asset] = sold.inventory
    return
end

# Apply an admitted fill to both accounts, collect fees, and add it to the ledger.
function settle_fill!(market::Market, buyer::Account, seller::Account, time::Int,
                      asset::Int, side::Int, price::Float64, units::Int, price_tick::Float64)
    buyer_before = quantity_units(buyer, buyer.inventory[asset])
    seller_before = quantity_units(seller, seller.inventory[asset])
    # The incoming side takes liquidity, even when its submitted instruction was a limit.
    quantity = quantity_units(buyer, units)
    maker_fee = execution_fee(market.fees.maker_rate, price, quantity, price_tick)
    taker_fee = execution_fee(market.fees.taker_rate, price, quantity, price_tick)
    buyer_fee, seller_fee = side > 0 ? (taker_fee, maker_fee) : (maker_fee, taker_fee)
    settle_trade!(buyer, seller, asset, price, units, market.unlimited_margin, buyer_fee, seller_fee)
    market.venue_cash += buyer_fee + seller_fee
    push!(market.fills, Fill(time, asset, side, quantity, price, buyer.id, seller.id,
        buyer_fee, seller_fee, buyer_before, quantity_units(buyer, buyer.inventory[asset]),
        seller_before, quantity_units(seller, seller.inventory[asset])))
    return
end

# Floor a signed request toward zero by applying the quantity grid to its magnitude.
function signed_order_ticks(account::Account, size::Real)
    size == typemin(Int) && throw(ArgumentError("the order size is too large"))
    return (size < 0 ? -1 : 1) * tick_count(abs(size), account.quantity_tick)
end

# Value the holdings at the quote midpoints and add the account's cash balance.
function marked_wealth(account::Account, observation)
    value = account.cash  # Short holdings contribute a negative amount below.
    for (asset, quotes) in enumerate(observation.quotes)
        holding = account.inventory[asset]
        iszero(holding) && continue
        value += quantity_units(account, holding) * (quotes.bid + quotes.ask) / 2
    end
    return value
end

# Replay the fills to calculate P&L on units this account has closed.
function realized_pnl(fills::AbstractVector, account::Account)
    n_assets = length(account.inventory)  # Keep a separate cost basis for each asset.
    held = zeros(Int, n_assets)  # Rebuild signed holdings from a flat account.
    average_price = zeros(n_assets)  # Average cost for a long or average proceeds for a short
    pnl = 0.0  # Accumulate realized gains and losses as units are closed.

    # Accounts start flat. Fees enter the cost for buys and proceeds for sells.
    for fill in fills
        if fill.buyer == account.id
            side = 1  # Purchases add to signed inventory.
            price = fill.price + fill.buyer_fee / fill.quantity
        elseif fill.seller == account.id
            side = -1  # Sales subtract from signed inventory.
            price = fill.price - fill.seller_fee / fill.quantity
        else
            continue  # Ignore fills between other accounts.
        end

        asset = fill.asset  # Use the position and cost basis for this asset only.
        fill_ticks = tick_count(fill.quantity, account.quantity_tick)
        before = held[asset]  # Old position determines how many units the fill can close.
        after = before + side * fill_ticks  # New signed position in ticks
        if before == 0 || sign(before) == side
            # Opening or adding to a position changes its average price.
            average_price[asset] = (abs(before) * average_price[asset] +
                fill_ticks * price) / abs(after)
        else
            # Only the units that close an existing holding realize P&L.
            closed = min(abs(before), fill_ticks)  # Any additional units open the opposite position.
            pnl += quantity_units(account, closed) * sign(before) * (price - average_price[asset])
            if after == 0 || sign(after) == side
                average_price[asset] = after == 0 ? 0.0 : price  # Reset the basis if flat or reversed.
            end
        end
        held[asset] = after
    end
    return pnl
end
