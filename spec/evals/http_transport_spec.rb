# frozen_string_literal: true

require "spec_helper"
require "socket"

# The request body is the contract with the engine: an A/B replay that varies
# `turn_state` is only an A/B if the field actually reaches POST /v1/responses.
RSpec.describe Insika::Evals::HttpTransport do
  # One-shot server: captures the JSON body, answers a minimal completed SSE stream.
  def capture_body
    server = TCPServer.new("127.0.0.1", 0)
    captured = nil
    thread = Thread.new do
      socket = server.accept
      length = 0
      while (line = socket.gets) && !line.strip.empty?
        length = line.split(":", 2).last.to_i if line.downcase.start_with?("content-length:")
      end
      captured = JSON.parse(socket.read(length))
      sse = "data: {\"type\":\"response.completed\",\"response\":{\"output\":[]}}\n\n"
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" \
                   "Content-Length: #{sse.bytesize}\r\nConnection: close\r\n\r\n#{sse}")
      socket.close
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
    thread.join(5)
    captured
  ensure
    thread&.kill
    server&.close
  end

  it "sends the turn's turn_state when the case sets one" do
    body = capture_body do |url|
      described_class.new(base_url: url, token: "t", timeout: 5)
                     .turn(agent: "bia", conv: "c1", message: "oi", turn_state: "<memoria_cliente>x</memoria_cliente>")
    end

    expect(body).to include("model" => "insika:bia", "user" => "c1", "input" => "oi",
                            "turn_state" => "<memoria_cliente>x</memoria_cliente>")
  end

  it "leaves turn_state out of the request when the case sets none" do
    body = capture_body do |url|
      described_class.new(base_url: url, token: "t", timeout: 5).turn(agent: "bia", conv: "c1", message: "oi")
    end

    expect(body).not_to have_key("turn_state")
  end
end
