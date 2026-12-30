require "./exec_wrapper"
require "http/client"
require "json"
require "base64"
require "./context"
require "./layer"
require "./http/cookie"
require "./http/server_response"

module Crowbar
  private alias PrimitiveResponse = IO | Bytes | String | Nil

  private class_getter log_output : IO = STDERR

  def self.handle_events(with handler : Proc(T, Context, U), layers : Tuple(*L) = Tuple.new) forall T, U, L
    handle_events(of_type: T, layers: layers) { |event, context| handler.call(event, context) }
  end

  def self.handle_events(of_type event_type : T.class, layers : Tuple(*L) = Tuple.new, &handler : T, Context -> U) forall T, U, L
    process_events(event_type, T, layers) { |event, context| yield event, context }
  end

  def self.handle_events(with handler : Proc(T, Context, U, Nil), layers : Tuple(*L) = Tuple.new) forall T, U, L
    handle_events(of_type: T, writing_to: U, layers: layers) { |event, context, response_io| handler.call(event, context, response_io) }
  end

  def self.handle_events(of_type event_type : T.class, writing_to response_io_type : U.class, layers : Tuple(*L) = Tuple.new, &handler : T, Context, U ->) forall T, U, L
    stream_events(event_type, T, U, layers) { |event, context, response_io| yield event, context, response_io }
  end

  # Nests the block in every layer, the first one outermost, each given `outcome`
  # by its `yield`. It is all resolved while compiling: without layers, only the
  # block is left.
  private macro within(layers, count, context, event, outcome, &block)
    {% for index in 0...count %}
      {{layers}}[{{index}}].call({{context}}, {{event}}) do
    {% end %}
    {{block.body}}
    {% for index in 0...count %}
      {{outcome}}
      end
    {% end %}
  end

  # `source` is what knows how to read the event: its own type, or an HTTP adapter.
  protected def self.process_events(source, event_type : E.class, layers : Tuple(*L), &handler : E, Context -> U) forall E, U, L
    host, _, port = ENV["AWS_LAMBDA_RUNTIME_API"].rpartition(':')
    client = HTTP::Client.new(host, port)

    loop do
      client.get("/2018-06-01/runtime/invocation/next") do |invocation|
        raise "Failed to retrieve invocation data: #{invocation.body_io.gets_to_end}" if invocation.status_code != 200

        ENV["_X_AMZN_TRACE_ID"] = invocation.headers["Lambda-Runtime-Trace-Id"]?
        context = Context.new(invocation)
        response = failure = nil
        answering = false

        begin
          event = read_event(source, invocation.body_io)

          {% begin %}
            within(layers, {{L.size}}, context, event, failure) do
              refuse_second_answer context if answering
              answering = true

              response = begin
                begin
                  result = yield event, context
                ensure
                  invocation.body_io.skip_to_end
                end

                client.post(
                  "/2018-06-01/runtime/invocation/#{context.aws_request_id}/response",
                  body: {% if U <= PrimitiveResponse %} result {% else %} result.to_json {% end %}
                )
              rescue ex
                failure = ex
                ex.inspect_with_backtrace log_output
                post_error client, context, ex
              end
            end
          {% end %}

          raise "No answer to invocation '#{context.aws_request_id}': a layer did not yield" unless answering
        rescue ex
          raise ex if answering && response.nil? # The answer itself could not be sent.
          ex.inspect_with_backtrace log_output

          unless answering
            invocation.body_io.skip_to_end
            response = post_error client, context, ex
          end
        end

        check_response context, response
      end
    end
  end

  # The same, for a handler that writes its answer as it goes.
  protected def self.stream_events(source, event_type : E.class, response_io_type : U.class, layers : Tuple(*L), &handler : E, Context, U ->) forall E, U, L
    host, _, port = ENV["AWS_LAMBDA_RUNTIME_API"].rpartition(':')
    hostname = URI.unwrap_ipv6(host)
    client = HTTP::Client.new(host, port)

    loop do
      client.get("/2018-06-01/runtime/invocation/next") do |invocation|
        raise "Failed to retrieve invocation data: #{invocation.body_io.gets_to_end}" if invocation.status_code != 200

        ENV["_X_AMZN_TRACE_ID"] = invocation.headers["Lambda-Runtime-Trace-Id"]?
        context = Context.new(invocation)
        response = failure = nil
        answering = false

        response_io = U.new(hostname, port, context.aws_request_id)

        begin
          event = read_event(source, invocation.body_io)

          {% begin %}
            within(layers, {{L.size}}, context, event, failure) do
              refuse_second_answer context if answering
              answering = true

              begin
                yield event, context, response_io
                response_io.write_termination
              rescue ex
                failure = ex
                ex.inspect_with_backtrace log_output
                response_io.write_exception ex
              ensure
                invocation.body_io.skip_to_end
              end

              response = response_io.read_response
            end
          {% end %}

          raise "No answer to invocation '#{context.aws_request_id}': a layer did not yield" unless answering
        rescue ex
          raise ex if answering && response.nil? # The answer itself could not be sent.
          ex.inspect_with_backtrace log_output

          unless answering
            invocation.body_io.skip_to_end
            response_io.write_exception ex
            response = response_io.read_response
          end
        end

        response_io.close_socket
        check_response context, response
      end
    end
  end

  private def self.read_event(type : Bytes.class, io : IO) : Bytes
    io.getb_to_end
  end

  private def self.read_event(type : String.class, io : IO) : String
    io.gets_to_end
  end

  private def self.read_event(type : IO.class, io : IO) : IO
    io
  end

  private def self.read_event(type : T.class, io : IO) : T forall T
    T.from_json(io)
  end

  private def self.refuse_second_answer(context : Context) : NoReturn
    raise "Invocation '#{context.aws_request_id}' was already answered: a layer yielded twice"
  end

  private def self.post_error(client : HTTP::Client, context : Context, ex : Exception) : HTTP::Client::Response
    client.post(
      "/2018-06-01/runtime/invocation/#{context.aws_request_id}/error",
      body: {errorMessage: ex.message, errorType: ex.class.name, stackTrace: ex.backtrace}.to_json
    )
  end

  private def self.check_response(context : Context, response : HTTP::Client::Response?) : Nil
    return if response && response.status_code == 202
    raise "Unexpected response when responding request '#{context.aws_request_id}': #{response.try(&.body)}"
  end

  private abstract class BaseResponseIO < IO
    include IO::Buffered

    private DEFAULT_STREAMING_HEADERS = <<-HEADERS
    Transfer-Encoding: chunked\r
    Trailer: Lambda-Runtime-Function-Error-Type, Lambda-Runtime-Function-Error-Body\r
    Lambda-Runtime-Function-Response-Mode: streaming\r

    HEADERS

    @content_type = "application/octet-stream"
    private property? writing_started = false

    protected def initialize(hostname : String, port : String, @aws_request_id : String)
      @socket = TCPSocket.new hostname, port
      @host_header = "Host: #{hostname}:#{port}\r\n"
      @closed = false
    end

    private def write_http_start_line(for response_type : String)
      @socket << "POST /2018-06-01/runtime/invocation/" << @aws_request_id << "/" << response_type << " HTTP/1.1\r\n"
    end

    private def write_exception_as_http_request(ex : Exception)
      body = {errorMessage: ex.message, errorType: ex.class.name, stackTrace: ex.backtrace}.to_json

      write_http_start_line for: "error"
      @socket << @host_header
      @socket << "Content-Type: application/json\r\n"
      @socket << "Content-Length: " << body.bytesize << "\r\n\r\n"

      @socket << body
    end

    private def write_exception_as_trailer(ex : Exception)
      @socket << "0\r\n"
      @socket << "Lambda-Runtime-Function-Error-Type: " << ex.class.name << "\r\n"
      @socket << "Lambda-Runtime-Function-Error-Body: "
      Base64.strict_encode(ex.inspect_with_backtrace, @socket)
      @socket << "\r\n\r\n"
    end

    protected def write_exception(ex : Exception)
      if writing_started?
        flush
        write_exception_as_trailer ex
      else
        write_exception_as_http_request ex
      end
    end

    private def write_prelude
      write_http_start_line for: "response"
      @socket << @host_header
      @writing_started = true
      @socket << DEFAULT_STREAMING_HEADERS << "Content-Type: " << @content_type << "\r\n\r\n"
    end

    protected def write_termination
      write_prelude unless writing_started?
      flush
      @socket << "0\r\n\r\n"
    end

    protected def read_response
      HTTP::Client::Response.from_io @socket
    end

    protected def close_socket
      @socket.close
    end

    def closed?
      @closed
    end

    def unbuffered_flush
      @socket.flush
    end

    def unbuffered_close
      @closed = true
    end

    def unbuffered_read(slice : Bytes)
      raise "Can't read from response buffer"
    end

    def unbuffered_write(slice : Bytes) : Nil
      write_prelude unless writing_started?

      slice.size.to_s(@socket, base: 16)
      @socket << "\r\n"
      @socket.write(slice)
      @socket << "\r\n"
      @socket.flush
    end

    def unbuffered_rewind
      @socket.rewind
    end
  end

  class ResponseIO < BaseResponseIO
    property content_type
  end

  class HttpResponseIO < BaseResponseIO
    property status_code : HTTP::Status = HTTP::Status::OK
    property headers : HTTP::Headers?
    property cookies : HTTP::Cookies?

    private PRELUDE_DELIMITER = Bytes.new(size: 8, value: 0)

    protected property bound_response : HttpServerResponse?

    @content_type = "application/vnd.awslambda.http-integration-response"

    private def write_prelude
      super

      prelude = String.build(capacity: 128) do |prelude_string|
        status_code = bound_response.try(&.status_code) || self.status_code.code
        headers = bound_response.try(&.headers) || self.headers
        cookies = bound_response.try(&.cookies) || self.cookies
        bound_response.try(&.wrote_headers = true)

        JSON.build(prelude_string) do |json|
          json.object do
            json.field "statusCode", status_code

            json.field "headers" do
              json.object do
                headers.each do |key, value|
                  json.string key
                  json.string do |io|
                    if value.is_a? Array(String)
                      value.join(io, ", ")
                    else
                      io << value
                    end
                  end
                end
              end
            end if headers

            json.field "cookies" do
              json.array { cookies.each { |cookie| json.string { |io| cookie.to_set_cookie_header io } } }
            end if cookies
          end
        end
        prelude_string.write PRELUDE_DELIMITER
      end.to_slice

      unbuffered_write prelude
    end
  end
end
