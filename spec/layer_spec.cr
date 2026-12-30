require "./spec_helper"

private record Order, id : Int32 { include JSON::Serializable }

# What happened, in order.
private JOURNAL = [] of String

private class Named
  include Crowbar::Layer

  def initialize(@name : String)
  end

  def call(context : Crowbar::Context, event : T, &) : Nil forall T
    JOURNAL << "#{@name} before"
    failure = yield
    JOURNAL << "#{@name} after#{failure.try { |ex| ": #{ex.message}" }}"
  end
end

private class ByType
  include Crowbar::Layer

  def call(context : Crowbar::Context, event : Order, &) : Nil
    JOURNAL << "order #{event.id}"
    yield
  end

  def call(context : Crowbar::Context, event : HTTP::Request, &) : Nil
    JOURNAL << "#{event.method} #{event.path}"
    yield
  end
end

# The specific and the general one, in the order that would hide the former if
# the first match won.
private class GeneralFirst
  include Crowbar::Layer

  def call(context : Crowbar::Context, event : T, &) : Nil forall T
    JOURNAL << "any #{T}"
    yield
  end

  def call(context : Crowbar::Context, event : Order, &) : Nil
    JOURNAL << "order"
    yield
  end
end

private class Faulty
  include Crowbar::Layer

  def initialize(@fault : Symbol)
  end

  def call(context : Crowbar::Context, event : T, &) : Nil forall T
    raise "before" if @fault == :before
    yield unless @fault == :never
    yield if @fault == :twice
    raise "after" if @fault == :after
  end
end

# Serves one invocation, and returns what happened, answer included.
private def journal(event : String, &serve : ->) : Array(String)
  JOURNAL.clear
  server = LambdaTestServer.new(event) do |context|
    body = context.request.body.try(&.gets_to_end) || ""
    kind = context.request.path.ends_with?("/error") ? "error #{LambdaTestServer::HandlerError.from_json(body).message}" : "answer #{body}"
    JOURNAL << kind
  end
  Crowbar.capture_log_output { LambdaTestServer.run(server) { serve.call } }
  JOURNAL.dup
end

private def buffered(layers, event = %({"id":7}), &handler : Order -> String) : Array(String)
  journal(event) { Crowbar.handle_events(of_type: Order, layers: layers) { |order, _| handler.call(order) } }
end

private def streamed(layers, event = %({"id":7}), &handler : Order -> String) : Array(String)
  journal(event) do
    Crowbar.handle_events(of_type: Order, writing_to: Crowbar::ResponseIO, layers: layers) { |order, _, io| io << handler.call(order) }
  end
end

describe Crowbar::Layer do
  it "runs around the invocation, the first layer outermost, and goes on after the answer" do
    expected = ["a before", "b before", "answer 7", "b after", "a after"]
    buffered({Named.new("a"), Named.new("b")}, &.id.to_s).should eq expected
    streamed({Named.new("a"), Named.new("b")}, &.id.to_s).should eq expected
  end

  it "wraps a handler given as a proc" do
    handler = ->(event : String, _context : Crowbar::Context) { event }
    journal("hi") { Crowbar.handle_events with: handler, layers: {Named.new("a")} }.should eq ["a before", "answer hi", "a after"]
  end

  it "chooses by the type of the event, and lets any other through" do
    buffered({ByType.new}, &.id.to_s).should eq ["order 7", "answer 7"]
    journal("hi") { Crowbar.handle_events(of_type: String, layers: {ByType.new}) { |event, _| event } }.should eq ["answer hi"]
  end

  it "prefers the most specific of its own" do
    buffered({GeneralFirst.new}, &.id.to_s).should eq ["order", "answer 7"]
    journal("hi") { Crowbar.handle_events(of_type: String, layers: {GeneralFirst.new}) { |event, _| event } }.should eq ["any String", "answer hi"]
  end

  it "is given the request of a web app" do
    server = HTTP::Server.new(&.response.print("hello"))
    request = %({"httpMethod":"GET","path":"/orders","headers":{}})
    result = journal(request) do
      Crowbar.handle_events with: server, using: Crowbar::ApplicationLoadBalancerAdapter, layers: {ByType.new, Named.new("a")}
    end
    result.first(2).should eq ["GET /orders", "a before"]
    result[2].should contain "hello"
    result.last.should eq "a after"
  end

  it "learns that the handler failed, after the error was reported" do
    expected = ["a before", "error boom", "a after: boom"]
    buffered({Named.new("a")}) { |_| raise "boom" }.should eq expected
    streamed({Named.new("a")}) { |_| raise "boom" }.should eq expected
  end

  it "always has the invocation answered, exactly once" do
    {
      before: ["error before"],
      after:  ["answer 7"],
      twice:  ["answer 7"],
    }.each do |fault, expected|
      buffered({Faulty.new(fault)}, &.id.to_s).should eq expected
      streamed({Faulty.new(fault)}, &.id.to_s).should eq expected
    end

    {buffered({Faulty.new(:never)}, &.id.to_s), streamed({Faulty.new(:never)}, &.id.to_s)}.each do |result|
      result.size.should eq 1
      result.first.should match /\Aerror No answer to invocation '.+': a layer did not yield\z/
    end
  end

  it "is not called for an event that cannot be read" do
    result = buffered({Named.new("a")}, event: %({"other":7}), &.id.to_s)
    result.size.should eq 1
    result.first.should start_with "error Missing"
  end
end
