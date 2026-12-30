# Something to run around every invocation, passed to `Crowbar.handle_events`.
#
# `yield` runs the handler and sends its answer, so what comes after it is work
# the caller does not wait for: Lambda only freezes the function once the next
# invocation is asked for, when every layer is done. That time is still billed,
# and counts towards the function's timeout.
#
# ```
# class Timing
#   include Crowbar::Layer
#
#   def call(context : Crowbar::Context, event : T, &) : Nil forall T
#     started_at = Time.instant
#     yield
#     puts "#{context.aws_request_id} took #{Time.instant - started_at}"
#   end
# end
#
# Crowbar.handle_events of_type: Event, layers: {Timing.new} do |event, context|
#   # ...
# end
# ```
#
# `T` is the type of the event the function handles. A layer may define `call` for
# some types only, or differently for each, by naming the type instead. Events of
# any other type go straight through it.
#
# An exception raised by the handler is reported to Lambda, and is what `yield`
# returns, or nil when there was none. It is never raised in a layer.
#
# Whatever a layer does, the invocation is answered exactly once: if it raises
# before `yield`, or does not `yield`, that failure is the answer; if it raises
# after, the failure is only logged. An event that cannot be read is answered with
# the error before any layer is called, as there is no event to give them. When
# the event is an `IO`, it can only be read once, by a layer or by the handler.
module Crowbar::Layer
  def call(context : Context, event : T, &) : Nil forall T
    yield
  end
end
