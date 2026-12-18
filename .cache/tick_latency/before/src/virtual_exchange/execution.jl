# The executor routes already materialized messages; it never invokes a policy or chooses an order.
function execute_message!(market::Market, book::OrderBook, owner::Symbol, time::Int, rank::Int, final_rank::Int, message::ExchangeMessage)
    message.asset == book.asset || throw(ArgumentError("message routed to the wrong asset"))
    if message isa NewOrder
        return submit_order!(market, owner, time, rank, final_rank, message.order, book)
    elseif message isa CancelOrder
        result = remove_quantity!(market, book, owner, message.order_id, typemax(Int), time, rank)
    else
        result = remove_quantity!(market, book, owner, message.order_id, message.ticks_to_remove, time, rank; status = :reduced)
    end
    compact_queues!(book)
    drain_pending!(market, book, time, rank)
    return result
end
