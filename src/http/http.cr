require "./server_response"
require "./adapters"

module Crowbar
  private alias Handler = HTTP::Handler | HTTP::Handler::HandlerProc

  protected def self.process_http_request(request : HTTP::Request, response : HttpServerResponse, handler : Handler)
    response.version = request.version
    context = HTTP::Server::Context.new(request, response)

    handler.call(context)
  rescue ex
    ex.inspect_with_backtrace log_output
    response.respond_with_status(:internal_server_error) unless response.closed? || response.wrote_headers?
  ensure
    response.flush
    response.output.close
  end

  # Where the requests come from. The adapters are modules, which could not be told
  # from the type of an event.
  private record AdaptedRequests(A), adapter : A

  private def self.read_event(source : AdaptedRequests, io : IO) : HTTP::Request
    source.adapter.parse_http_request io
  end

  def self.handle_events(with http_handler : Handler, using adapter : BufferedAdapter, layers : Tuple(*L) = Tuple.new) forall L
    process_events(AdaptedRequests.new(adapter), HTTP::Request, layers) do |request, _context|
      response = HttpServerResponse.new(IO::Memory.new)
      process_http_request request, response, http_handler
      adapter.serialize_http_response response
    end
  end

  def self.handle_events(with http_handler : Handler, using adapter : StreamingAdapter(T), layers : Tuple(*L) = Tuple.new) forall T, L
    stream_events(AdaptedRequests.new(adapter), HTTP::Request, T, layers) do |request, _context, response_io|
      response = HttpServerResponse.new(response_io)
      response_io.bound_response = response
      process_http_request request, response, http_handler
    end
  end

  def self.handle_events(with http_server : HTTP::Server, using adapter : BufferedAdapter, layers : Tuple(*L) = Tuple.new) forall L
    handle_events with: http_server.handler, using: adapter, layers: layers
  end

  def self.handle_events(with http_server : HTTP::Server, using adapter : StreamingAdapter(T), layers : Tuple(*L) = Tuple.new) forall T, L
    handle_events with: http_server.handler, using: adapter, layers: layers
  end
end
