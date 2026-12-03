# frozen_string_literal: true

require "spec_helper"
require "async"
require_relative "../../../lib/insika/server/app"

# Route contract from- with Rack::MockRequest + DOUBLE bus/stores
# (doubles in spec/support/server_doubles.rb). No real Executor/RubyLLM
# component is touched.
RSpec.describe Insika::Server::App do
  def event(type, data = {}, task_id: "t-1")
    Insika::Event.new(type: type, data: data, meta: { task_id: task_id })
  end

  def build_app(bus: ServerBusDouble.new, event_stream: ServerEventStreamDouble.new,
                session_store: ServerStoreDouble.new(nil), task_store: ServerStoreDouble.new(nil),
                config: {}, a2a: nil, provisioner: nil, workflow_registry: nil, onboarding: nil,
                profiles: nil, logger: nil, token_store: nil, tool_registry: nil, mcp_store: nil,
                settings_store: nil, skill_catalog: nil)
    described_class.new(
      command_bus: bus, event_stream: event_stream,
      session_store: session_store, task_store: task_store,
      a2a: a2a, provisioner: provisioner, workflow_registry: workflow_registry,
      onboarding: onboarding, profiles: profiles, logger: logger,
      token_store: token_store, tool_registry: tool_registry, mcp_store: mcp_store,
      settings_store: settings_store, skill_catalog: skill_catalog,
      config: { sync_timeout: 0.05, gateway_token: TOKEN }.merge(config)
    )
  end

  # Every route except the public allowlist needs the gateway Bearer, so the default
  # request carries it. `auth: nil` sends none (the gate's own cases); `auth: "x"` sends
  # a wrong one.
  TOKEN = "sekret"

  def call(app, method, path, body: nil, auth: TOKEN, version: nil)
    opts = { method: method }
    opts[:input] = body if body
    env = Rack::MockRequest.env_for(path, opts)
    env["HTTP_AUTHORIZATION"] = "Bearer #{auth}" if auth
    env["HTTP_INSIKA_VERSION"] = version if version
    app.call(env)
  end

  def json_body(resp) = JSON.parse(resp.join)

  # The gate lives in `route`, before the dispatch, as an ALLOWLIST of public routes.
  # It used to be each handler's job to call it, and the generic /v1/commands/:type
  # never did: every authoring Command (write_agent_file, upsert_llm_provider,
  # delete_agent…) was reachable by anyone who knew the URL, as were the session/task
  # reads. These cases are the guard for that class, not for one route.
  describe "the gateway gate (fail-closed by default)" do
    # Duck-typed stubs: the gate answers before any of them is touched.
    let(:registry) { Class.new { def catalog = [] }.new }
    let(:onboarding) do
      Class.new do
        def start_md(base_url:) = "# start #{base_url}"
        def models_json(base_url:) = { base_url: base_url }
        def docs_index(base_url:) = []
        def doc(_slug) = "# doc"
      end.new
    end

    it "refuses every mutating/reading v1 route without a Bearer" do
      bus = ServerBusDouble.new { { task_id: "t" } }
      app = build_app(bus: bus, workflow_registry: registry, provisioner: Object.new)
      [%w[POST /v1/commands/write_data_tool], %w[POST /v1/commands/delete_agent],
       %w[POST /v1/sessions], %w[POST /v1/messages], %w[POST /v1/responses],
       %w[POST /v1/tools/manifest], %w[POST /v1/agents], %w[POST /v1/workflows/flow],
       %w[GET /v1/workflows], %w[GET /v1/sessions/s-1], %w[GET /v1/tasks/t-1],
       %w[GET /v1/events]].each do |method, path|
        status, = call(app, method, path, body: "{}", auth: nil)
        expect(status).to eq(401), "expected 401 for #{method} #{path}, got #{status}"
      end
      expect(bus.dispatched).to be_empty # nothing reached the bus
    end

    it "refuses a wrong Bearer" do
      status, = call(build_app, "POST", "/v1/commands/write_data_tool", body: "{}", auth: "WRONG")
      expect(status).to eq(401)
    end

    it "is 503 (not open) when no token is configured at all" do
      app = build_app(config: { gateway_token: nil })
      status, = call(app, "POST", "/v1/commands/write_data_tool", body: "{}", auth: nil)
      expect(status).to eq(503)
    end

    it "keeps the public routes open: /up and the onboarding surface" do
      app = build_app(onboarding: onboarding, config: { gateway_token: nil })
      expect(call(app, "GET", "/up", auth: nil).first).to eq(200)
      expect(call(app, "GET", "/start.md", auth: nil).first).to eq(200)
      expect(call(app, "GET", "/models.json", auth: nil).first).to eq(200)
      expect(call(app, "GET", "/docs", auth: nil).first).to eq(200)
      expect(call(app, "GET", "/docs/TOOLS.md", auth: nil).first).to eq(200)
    end

    it "an unknown route answers the gate first (no route enumeration)" do
      expect(call(build_app, "GET", "/v1/whatever", auth: nil).first).to eq(401)
    end
  end

  # the `/v1` contract is versioned by date. Runs before the
  # gateway gate on purpose — see version_gate's comment.
  describe "the /v1 version gate" do
    it "no header -> current (only) behaviour, request proceeds" do
      bus = ServerBusDouble.new { { task_id: "t" } }
      status, = call(build_app(bus: bus), "POST", "/v1/commands/cancel_task", body: "{}")
      expect(status).to eq(202)
    end

    it "the known version -> request proceeds" do
      bus = ServerBusDouble.new { { task_id: "t" } }
      status, = call(build_app(bus: bus), "POST", "/v1/commands/cancel_task",
                      body: "{}", version: "2026-08-08")
      expect(status).to eq(202)
    end

    it "an unknown version -> 400, before auth is even checked" do
      status, _h, resp = call(build_app, "POST", "/v1/commands/cancel_task",
                               body: "{}", auth: nil, version: "1999-01-01")
      expect(status).to eq(400)
      expect(json_body(resp)["error"]["message"]).to include("1999-01-01")
    end

    it "does not gate /a2a or /channels — only the /v1 segment" do
      status, = call(build_app, "GET", "/.well-known/agent-card.json",
                      auth: nil, version: "1999-01-01")
      expect(status).to eq(404) # no @a2a injected here — parity, not the version gate
    end
  end

  describe "POST /v1/commands/:type (generic)" do
    it "translates body into Command(type, payload, transport: :http)" do
      bus = ServerBusDouble.new { |_c| { task_id: "t-9" } }
      app = build_app(bus: bus)

      call(app, "POST", "/v1/commands/cancel_task", body: '{"task_id":"t-9"}')

      cmd = bus.dispatched.last
      expect(cmd.type).to eq(:cancel_task)
      expect(cmd.payload).to eq(task_id: "t-9")
      expect(cmd.meta[:transport]).to eq(:http)
    end

    # Stamped like on every other surface. It is nil for an operator (this
    # route is operator-only), which is exactly why a tenant-scoped command
    # such as forget_customer ALSO reads a `tenant` from its payload.
    it "carries the principal's tenant in meta (nil for an operator)" do
      bus = ServerBusDouble.new { |_c| { task_id: "t" } }
      call(build_app(bus: bus), "POST", "/v1/commands/forget_customer",
           body: '{"customer":"123","tenant":"acme"}')

      cmd = bus.dispatched.last
      expect(cmd.meta[:tenant]).to be_nil
      expect(cmd.payload).to eq(customer: "123", tenant: "acme")
    end

    it "control result (Data) -> 200 with to_h" do
      session = Insika::SessionStore::Session.new(
        id: "s-1", messages: [], vars: {}, memory_refs: [],
        created_at: "t", updated_at: "t"
      )
      app = build_app(bus: ServerBusDouble.new { session })

      status, _h, resp = call(app, "POST", "/v1/commands/create_session", body: "{}")

      expect(status).to eq(200)
      expect(json_body(resp)).to include("id" => "s-1")
    end

    it "turn result ({task_id:}) -> 202" do
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } })

      status, _h, resp = call(app, "POST", "/v1/commands/send_message", body: "{}")

      expect(status).to eq(202)
      expect(json_body(resp)).to eq("task_id" => "t-1")
    end
  end

  describe "A2A edge" do
    let(:a2a) do
      Class.new do
        attr_reader :received
        def rpc(body) = (@received = body; { "jsonrpc" => "2.0", "id" => body["id"], "result" => { "ok" => true } })
        def agent_card = { "name" => "assistant", "url" => "u/a2a" }
      end.new
    end

    it "POST /a2a delegates to @a2a.rpc and responds 200 with the envelope" do
      app = build_app(a2a: a2a)
      status, _h, resp = call(app, "POST", "/a2a", body: '{"jsonrpc":"2.0","id":"1","method":"tasks/get"}')
      expect(status).to eq(200)
      expect(json_body(resp)).to include("result" => { "ok" => true })
      expect(a2a.received["method"]).to eq("tasks/get")
    end

    it "malformed JSON -> 200 with -32700 envelope (not an HTTP error)" do
      app = build_app(a2a: a2a)
      status, _h, resp = call(app, "POST", "/a2a", body: "{ not json")
      expect(status).to eq(200)
      expect(json_body(resp).dig("error", "code")).to eq(-32_700)
    end

    it "GET /.well-known/agent-card.json -> 200 with the card" do
      app = build_app(a2a: a2a)
      status, _h, resp = call(app, "GET", "/.well-known/agent-card.json")
      expect(status).to eq(200)
      expect(json_body(resp)).to include("name" => "assistant")
    end

    it "without @a2a (default): A2A routes -> 404 (parity)" do
      app = build_app # a2a: nil
      expect(call(app, "POST", "/a2a", body: "{}").first).to eq(404)
      expect(call(app, "GET", "/.well-known/agent-card.json").first).to eq(404)
    end

    it "empty body becomes payload {}" do
      bus = ServerBusDouble.new { { task_id: "t" } }
      app = build_app(bus: bus)

      call(app, "POST", "/v1/commands/send_message")

      expect(bus.dispatched.last.payload).to eq({})
    end
  end

  describe "POST /v1/sessions (sugar)" do
    it "dispatches :create_session and responds 201 {session}" do
      session = Insika::SessionStore::Session.new(
        id: "s-1", messages: [], vars: { "a" => 1 }, memory_refs: [],
        created_at: "t", updated_at: "t"
      )
      bus = ServerBusDouble.new { session }
      app = build_app(bus: bus)

      status, _h, resp = call(app, "POST", "/v1/sessions", body: '{"vars":{"a":1}}')

      expect(bus.dispatched.last.type).to eq(:create_session)
      expect(bus.dispatched.last.payload).to eq(vars: { a: 1 })
      expect(status).to eq(201)
      expect(json_body(resp)["session"]).to include("id" => "s-1")
    end
  end

  describe "POST /v1/messages (sugar)" do
    it "dispatches :send_message with the translated payload (stream=false)" do
      bus = ServerBusDouble.new { { task_id: "t-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" })])
      app = build_app(bus: bus, event_stream: stream)

      call(app, "POST", "/v1/messages?stream=false",
           body: '{"agent":"sales","message":"oi"}')

      cmd = bus.dispatched.last
      expect(cmd.type).to eq(:send_message)
      expect(cmd.payload).to eq(agent: "sales", message: "oi")
    end

    # the aggregated form is the one that can report `merged`, so
    # it is the one that declares itself coalescable. The streaming form cannot —
    # once the stream is open there is no way to say "you do not own the reply".
    it "declares the coalescable transport only for stream=false" do
      bus = ServerBusDouble.new { { task_id: "t-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" })])
      app = build_app(bus: bus, event_stream: stream)

      call(app, "POST", "/v1/messages?stream=false", body: '{"agent":"sales","message":"oi"}')
      expect(bus.dispatched.last.meta[:transport]).to eq(:"http:json")

      call(app, "POST", "/v1/messages", body: '{"agent":"sales","message":"oi"}')
      expect(bus.dispatched.last.meta[:transport]).to eq(:http)
    end

    it "a merged message answers 200 {task_id, merged} and opens NO stream" do
      bus = ServerBusDouble.new { { task_id: "t-open", merged: true } }
      # Would be delivered if the handler streamed — it must not.
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "a resposta" })])
      app = build_app(bus: bus, event_stream: stream)

      status, headers, body = call(app, "POST", "/v1/messages?stream=false",
                                   body: '{"agent":"sales","message":"1234567"}')

      expect(status).to eq(200)
      expect(headers["content-type"]).to include("application/json")
      expect(JSON.parse(body.join)).to eq({ "task_id" => "t-open", "merged" => true })
      expect(body.join).not_to include("a resposta")
    end

    it "a steered message answers 200 {task_id, steered} and opens NO stream either" do
      bus = ServerBusDouble.new { { task_id: "t-running", steered: true } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "a resposta" })])
      app = build_app(bus: bus, event_stream: stream)

      status, _headers, body = call(app, "POST", "/v1/messages?stream=false",
                                    body: '{"agent":"sales","message":"e no sábado?"}')

      expect(status).to eq(200)
      expect(JSON.parse(body.join)).to eq({ "task_id" => "t-running", "steered" => true })
      expect(body.join).not_to include("a resposta")
    end

    it "forwards the declared channel capabilities to the command (WS9, saída)" do
      bus = ServerBusDouble.new { { task_id: "t-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" })])
      app = build_app(bus: bus, event_stream: stream)

      call(app, "POST", "/v1/messages?stream=false",
           body: '{"agent":"sales","message":"oi","channel":{"capabilities":["image_output"]}}')

      expect(bus.dispatched.last.payload[:channel]).to eq(capabilities: %w[image_output])
    end

    it "an UNKNOWN channel capability is refused BEFORE dispatch (422)" do
      bus = ServerBusDouble.new { { task_id: "t-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" })])
      app = build_app(bus: bus, event_stream: stream)

      status, _headers, body = call(app, "POST", "/v1/messages?stream=false",
                                    body: '{"agent":"sales","message":"oi","channel":{"capabilities":["video_output"]}}')

      expect(status).to eq(422)
      expect(JSON.parse(body.join)).to eq(
        "error" => { "class" => "Insika::ValidationError",
                     "message" => "unknown channel capability: video_output" }
      )
      expect(bus.dispatched).to be_empty
    end

    it "a well-formed DOCUMENT content part is accepted (additive to the contract)" do
      bus = ServerBusDouble.new { { task_id: "t-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" })])
      app = build_app(bus: bus, event_stream: stream)

      status, = call(app, "POST", "/v1/messages?stream=false",
                     body: '{"agent":"sales","message":"","parts":' \
                          '[{"type":"document","url":"https://cdn.example.com/receita.pdf"}]}')

      expect(status).to eq(200)
      expect(bus.dispatched.last.payload[:parts]).to eq(
        [{ type: "document", url: "https://cdn.example.com/receita.pdf" }]
      )
    end

    it "a DOCUMENT part without url is a MALFORMED content part (422)" do
      bus = ServerBusDouble.new { { task_id: "t-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" })])
      app = build_app(bus: bus, event_stream: stream)

      status, = call(app, "POST", "/v1/messages?stream=false",
                     body: '{"agent":"sales","message":"oi","parts":[{"type":"document"}]}')

      expect(status).to eq(422)
      expect(bus.dispatched).to be_empty
    end

    it "a MALFORMED content part is refused BEFORE dispatch (422)" do
      bus = ServerBusDouble.new { { task_id: "t-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" })])
      app = build_app(bus: bus, event_stream: stream)

      status, _headers, body = call(app, "POST", "/v1/messages?stream=false",
                                    body: '{"agent":"sales","message":"oi","parts":[{"type":"video","url":"x"}]}')

      expect(status).to eq(422)
      expect(JSON.parse(body.join).dig("error", "message")).to include("malformed content part")
      expect(bus.dispatched).to be_empty
    end
  end

  describe "workflows exposed" do
    # Read-only registry double: exposes a discovery catalog.
    def registry_double(catalog = [])
      Class.new do
        def initialize(catalog) = (@catalog = catalog)
        def catalog = @catalog
      end.new(catalog)
    end

    it "GET /v1/workflows returns the catalog (READ — no dispatch)" do
      cat = [{ "name" => "flow", "description" => "d", "input_schema" => { "type" => "object" }, "output_schema" => nil }]
      bus = ServerBusDouble.new
      app = build_app(bus: bus, workflow_registry: registry_double(cat))

      status, _h, resp = call(app, "GET", "/v1/workflows")

      expect(status).to eq(200)
      expect(json_body(resp)).to eq("workflows" => cat)
      expect(bus.dispatched).to be_empty
    end

    it "POST /v1/workflows/:name (async default) -> 202 {run_id, task_id} + dispatches :trigger_workflow from the route" do
      bus = ServerBusDouble.new { { task_id: "run-1", run_id: "run-1" } }
      app = build_app(bus: bus, workflow_registry: registry_double)

      status, _h, resp = call(app, "POST", "/v1/workflows/flow",
                              body: '{"agent":"sales","input":{"q":"x"},"session_id":"s-1"}')

      expect(status).to eq(202)
      expect(json_body(resp)).to eq("run_id" => "run-1", "task_id" => "run-1")
      cmd = bus.dispatched.last
      expect(cmd.type).to eq(:trigger_workflow)
      expect(cmd.payload).to eq(workflow: "flow", agent: "sales", input: { q: "x" }, session_id: "s-1")
      expect(cmd.meta[:transport]).to eq(:http)
    end

    it "POST /v1/workflows/:name?stream=true -> 200 SSE body (streams the run)" do
      bus = ServerBusDouble.new { { task_id: "run-1", run_id: "run-1" } }
      stream = ServerEventStreamDouble.new([event(:task_completed, { content: "" }, task_id: "run-1")])
      app = build_app(bus: bus, event_stream: stream, workflow_registry: registry_double)

      status, headers, body = call(app, "POST", "/v1/workflows/flow?stream=true", body: '{"agent":"sales"}')

      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("text/event-stream")
      expect(body).to be_a(Insika::Server::SSEBody)
    end

    it "workflows NOT exposed (registry nil) -> 404 on both routes (parity)" do
      app = build_app(workflow_registry: nil)
      expect(call(app, "GET", "/v1/workflows").first).to eq(404)
      expect(call(app, "POST", "/v1/workflows/flow", body: "{}").first).to eq(404)
    end
  end

  describe "reads (never Commands)" do
    it "GET /v1/sessions/:id calls the store and does NOT dispatch" do
      session = Insika::SessionStore::Session.new(
        id: "s-1", messages: [], vars: {}, memory_refs: [],
        created_at: "t", updated_at: "t"
      )
      bus = ServerBusDouble.new
      app = build_app(bus: bus, session_store: ServerStoreDouble.new(session))

      status, _h, resp = call(app, "GET", "/v1/sessions/s-1")

      expect(status).to eq(200)
      expect(json_body(resp)["session"]).to include("id" => "s-1")
      expect(bus.dispatched).to be_empty
    end

    it "GET /v1/tasks/:id calls the store and does NOT dispatch" do
      task = Insika::TaskStore::Task.new(
        id: "t-1", status: :completed, command: {}, session_id: nil,
        executions: [], mailbox_state: {}, timing: nil,
        created_at: "t", updated_at: "t"
      )
      bus = ServerBusDouble.new
      app = build_app(bus: bus, task_store: ServerStoreDouble.new(task))

      status, _h, resp = call(app, "GET", "/v1/tasks/t-1")

      expect(status).to eq(200)
      expect(json_body(resp)["task"]).to include("id" => "t-1", "status" => "completed")
      expect(bus.dispatched).to be_empty
    end

    it "GET /v1/tasks/:id serializes executions as readable JSON objects" do
      execution = Insika::TaskStore::Execution.new(
        attempt: 1, started_at: "a", finished_at: "b", outcome: "failed",
        error: { "class" => "Insika::ProviderError", "message" => "x" }
      )
      task = Insika::TaskStore::Task.new(
        id: "t-1", status: :failed, command: {}, session_id: nil,
        executions: [execution], mailbox_state: {}, timing: nil, created_at: "t", updated_at: "t"
      )
      app = build_app(task_store: ServerStoreDouble.new(task))

      _status, _h, resp = call(app, "GET", "/v1/tasks/t-1")

      exec = json_body(resp)["task"]["executions"].first
      expect(exec).to be_a(Hash) # not an opaque string "#<data ...>"
      expect(exec["outcome"]).to eq("failed")
      expect(exec["error"]).to eq("class" => "Insika::ProviderError", "message" => "x")
    end

    it "read of a non-existent session -> 404 with the standard error body" do
      app = build_app(session_store: ServerStoreDouble.new(nil))

      status, _h, resp = call(app, "GET", "/v1/sessions/nope")

      expect(status).to eq(404)
      expect(json_body(resp)["error"]["class"]).to eq("Insika::NotFoundError")
    end
  end

  describe "error->status mapping" do
    it "malformed JSON -> 400, zero dispatch" do
      bus = ServerBusDouble.new
      app = build_app(bus: bus)

      status, _h, resp = call(app, "POST", "/v1/commands/x", body: "{oops")

      expect(status).to eq(400)
      expect(json_body(resp)["error"]["class"]).to eq("JSON::ParserError")
      expect(bus.dispatched).to be_empty
    end

    it "ValidationError -> 422" do
      app = build_app(bus: ServerBusDouble.new { raise Insika::ValidationError, "ruim" })

      status, _h, resp = call(app, "POST", "/v1/commands/x", body: "{}")

      expect(status).to eq(422)
      expect(json_body(resp)["error"]).to eq(
        "class" => "Insika::ValidationError", "message" => "ruim"
      )
    end

    it "NotFoundError -> 404" do
      app = build_app(bus: ServerBusDouble.new { raise Insika::NotFoundError, "sumiu" })

      status, = call(app, "POST", "/v1/commands/x", body: "{}")

      expect(status).to eq(404)
    end

    it "generic StandardError -> 500 with the envelope, and the ref reaches the log" do
      logged = []
      logger = Object.new.tap { |l| l.define_singleton_method(:puts) { |msg| logged << msg } }
      app = build_app(bus: ServerBusDouble.new { raise "boom" }, logger: logger)

      status, _h, resp = call(app, "POST", "/v1/commands/x", body: "{}")

      expect(status).to eq(500)
      error = json_body(resp)["error"]
      expect(error["class"]).to eq("RuntimeError")
      expect(error["message"]).to eq("boom")
      expect(error["retryable"]).to be(true)
      expect(error["retry_after"]).to eq(1)
      expect(error["error_ref"]).to match(/\Aerr_[0-9a-f]{16}\z/)
      # The ref is only real if the SAME one is in the process log.
      expect(logged.size).to eq(1)
      expect(logged.first).to include(error["error_ref"], "RuntimeError", "boom")
    end

    it "4xx bodies stay bare — no retry envelope on a client error" do
      app = build_app(bus: ServerBusDouble.new { raise Insika::NotFoundError, "sumiu" })

      status, _h, resp = call(app, "POST", "/v1/commands/x", body: "{}")

      expect(status).to eq(404)
      error = json_body(resp)["error"]
      expect(error.keys).to contain_exactly("class", "message")
    end

    it "synchronous dispatch timeout -> 504" do
      bus = ServerBusDouble.new { Async::Task.current.sleep(0.3) }
      app = build_app(bus: bus)

      status = nil
      Sync { status, = call(app, "POST", "/v1/commands/x", body: "{}") }

      expect(status).to eq(504)
    end

    it "A8: a classified ProviderError quotes its own retry guidance on the 500 envelope" do
      error = Insika::ProviderError.new("quota", kind: :rate_limited_long,
                                                 retryable: true, retry_after: 300)
      app = build_app(bus: ServerBusDouble.new { raise error })

      status, _h, resp = call(app, "POST", "/v1/commands/x", body: "{}")

      expect(status).to eq(500)
      envelope = json_body(resp)["error"]
      expect(envelope["kind"]).to eq("rate_limited_long")
      expect(envelope["retryable"]).to be(true)
      expect(envelope["retry_after"]).to eq(300)
    end

    it "B9: a fatal ProviderError is not retryable (no blanket retry guidance)" do
      error = Insika::ProviderError.new("auth", kind: :fatal, retryable: false)
      app = build_app(bus: ServerBusDouble.new { raise error })

      status, _h, resp = call(app, "POST", "/v1/commands/x", body: "{}")

      expect(status).to eq(500)
      expect(json_body(resp)["error"]["retryable"]).to be(false)
    end

    it "the only 403s are the WS1 operator-surface gate and the eval seeding gate" do
      source = File.read(File.expand_path("../../../lib/insika/server/app.rb", __dir__))
      # exactly two deliberate 403s: the tenant-vs-operator surface boundary, and
      # the seed route while `evals.seeding` is off. Anything else is a bug.
      expect(source.scan(/\b403\b/).size).to eq(2)
      expect(source).to include('auth_error(403, "operator surface")')
      expect(source).to include('auth_error(403, "seeding is off (settings evals.seeding)")')
    end
  end

  # POST /v1/conversations/:id/seed — the snapshot an eval case starts from. Gated
  # twice: the gateway Bearer like every /v1 route, and the platform setting
  # `evals.seeding` (off = 403, fail-closed; no settings store at all = off).
  describe "POST /v1/conversations/:id/seed" do
    Seeded = Struct.new(:id) do
      def to_h = { "id" => id, "messages" => [] }
    end

    def settings(seeding:)
      store = Insika::SettingsStore.new(config_store: Insika::ConfigStore.new(store: Insika::Stores::Memory.new))
      store.update("evals" => { "seeding" => seeding })
      store
    end

    def seed_app(bus, seeding: true, settings_store: settings(seeding: seeding))
      described_class.new(command_bus: bus, event_stream: ServerEventStreamDouble.new,
                          session_store: ServerStoreDouble.new(nil), task_store: ServerStoreDouble.new(nil),
                          settings_store: settings_store, config: { sync_timeout: 0.05, gateway_token: TOKEN })
    end

    let(:state) { { evidence: { ids: ["SKU-1"] }, memory: { facts: { size: "38" } } } }

    it "with the setting on: dispatches :seed_session with the id, the state and the customer -> 200 {session}" do
      bus = ServerBusDouble.new { |c| Seeded.new(c.payload[:id]) }
      status, _h, resp = call(seed_app(bus), "POST", "/v1/conversations/eval-c1/seed",
                              body: JSON.generate(state.merge(customer: "c-9")))

      expect(status).to eq(200)
      expect(json_body(resp)["session"]["id"]).to eq("eval-c1")
      command = bus.dispatched.first
      expect(command.type).to eq(:seed_session)
      expect(command.payload).to eq(id: "eval-c1", state: state, customer: "c-9")
      expect(command.meta[:transport]).to eq(:http)
    end

    # The eval transport percent-encodes the conversation id into the path; the
    # turn sends it raw in `user`. Both must land on the same session.
    it "decodes a percent-encoded conversation id (the turn's `user` is the raw one)" do
      bus = ServerBusDouble.new { |c| Seeded.new(c.payload[:id]) }
      call(seed_app(bus), "POST", "/v1/conversations/loja-a%3Aeval-c1/seed", body: JSON.generate(state))

      expect(bus.dispatched.first.payload[:id]).to eq("loja-a:eval-c1")
    end

    it "passes the agent beside the state" do
      bus = ServerBusDouble.new { |c| Seeded.new(c.payload[:id]) }
      call(seed_app(bus), "POST", "/v1/conversations/eval-c1/seed", body: JSON.generate(state.merge(agent: "shop")))

      expect(bus.dispatched.first.payload).to eq(id: "eval-c1", state: state, agent: "shop")
    end

    it "without a customer the payload carries none" do
      bus = ServerBusDouble.new { |c| Seeded.new(c.payload[:id]) }
      call(seed_app(bus), "POST", "/v1/conversations/eval-c1/seed", body: JSON.generate(state))

      expect(bus.dispatched.first.payload).to eq(id: "eval-c1", state: state)
    end

    it "with the setting off -> 403, nothing reaches the bus" do
      bus = ServerBusDouble.new
      status, _h, resp = call(seed_app(bus, seeding: false), "POST", "/v1/conversations/eval-c1/seed",
                              body: JSON.generate(state))

      expect(status).to eq(403)
      expect(json_body(resp)["error"]["message"]).to include("evals.seeding")
      expect(bus.dispatched).to be_empty
    end

    it "with no settings store at all -> 403 (fail-closed)" do
      bus = ServerBusDouble.new
      status, = call(seed_app(bus, settings_store: nil), "POST", "/v1/conversations/eval-c1/seed", body: "{}")

      expect(status).to eq(403)
      expect(bus.dispatched).to be_empty
    end

    it "needs the gateway Bearer like every /v1 route" do
      status, = call(seed_app(ServerBusDouble.new), "POST", "/v1/conversations/eval-c1/seed", body: "{}", auth: nil)
      expect(status).to eq(401)
    end

    it "a conversation that already has messages -> 409 (ConflictError)" do
      bus = ServerBusDouble.new { raise Insika::ConflictError, "session eval-c1 already has 2 message(s)" }
      status, _h, resp = call(seed_app(bus), "POST", "/v1/conversations/eval-c1/seed", body: JSON.generate(state))

      expect(status).to eq(409)
      expect(json_body(resp)["error"]["class"]).to eq("Insika::ConflictError")
    end
  end

  describe "stream=false aggregates at the terminal" do
    it "accumulates :content deltas and responds at :task_completed" do
      events = [event(:content, { delta: "a" }), event(:content, { delta: "b" }),
                event(:task_completed, { content: "ab" })]
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } },
                      event_stream: ServerEventStreamDouble.new(events))

      status, _h, resp = call(app, "POST", "/v1/messages?stream=false", body: "{}")

      body = json_body(resp)
      expect(status).to eq(200)
      expect(body["content"]).to eq("ab")
      expect(body["task_id"]).to eq("t-1")
      expect(body["events"].size).to eq(3)
    end

    it "responds with error: on :task_failed" do
      events = [event(:task_failed, { error: "Insika::ProviderError", message: "x" })]
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } },
                      event_stream: ServerEventStreamDouble.new(events))

      status, _h, resp = call(app, "POST", "/v1/messages?stream=false", body: "{}")

      body = json_body(resp)
      expect(status).to eq(200)
      expect(body["error"]).to eq("class" => "Insika::ProviderError", "message" => "x")
    end

    it "A8: a classified :task_failed carries kind/retryable/retry_after in the envelope" do
      events = [event(:task_failed, { error: "Insika::ProviderError", message: "x",
                                      kind: :rate_limited_long, retryable: true, retry_after: 120 })]
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } },
                      event_stream: ServerEventStreamDouble.new(events))

      _status, _h, resp = call(app, "POST", "/v1/messages?stream=false", body: "{}")

      body = json_body(resp)
      expect(body["error"]).to include(
        "class" => "Insika::ProviderError", "message" => "x",
        "kind" => "rate_limited_long", "retryable" => true, "retry_after" => 120
      )
    end

    it "A8: an unclassified failure stays a bare class+message (no invented guidance)" do
      events = [event(:task_failed, { error: "Insika::ProviderError", message: "x" })]
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } },
                      event_stream: ServerEventStreamDouble.new(events))

      _status, _h, resp = call(app, "POST", "/v1/messages?stream=false", body: "{}")

      body = json_body(resp)
      expect(body["error"].keys).to contain_exactly("class", "message")
    end

    it "reports :task_cancelled as error (never success)" do
      events = [event(:content, { delta: "parcial" }), event(:task_cancelled, { task_id: "t-1" })]
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } },
                      event_stream: ServerEventStreamDouble.new(events))

      _status, _h, resp = call(app, "POST", "/v1/messages?stream=false", body: "{}")

      body = json_body(resp)
      expect(body).not_to have_key("content")
      expect(body["error"]["class"]).to eq("Insika::CancelledError")
    end

    # Under load, other sessions' turns stream deltas while this request is
    # still dispatching (before `bind`). An unfiltered subscription filled its
    # 1000-event cap with THEIR events and closed: the stream ended with no
    # terminal event.
    it "does not overflow on other sessions' events emitted during the dispatch" do
      stream = Insika::EventStream.new
      ev = ->(type, data, task, session) { Insika::Event.new(type: type, data: data, meta: { task_id: task, session_id: session }) }
      bus = ServerBusDouble.new do
        1_001.times { |i| stream.emit(ev.call(:content, { delta: "x" }, "other-#{i}", "s-other")) }
        stream.emit(ev.call(:content, { delta: "oi" }, "t-1", "s-1"))
        stream.emit(ev.call(:task_completed, { output: "oi" }, "t-1", "s-1"))
        { task_id: "t-1" }
      end
      app = build_app(bus: bus, event_stream: stream)

      _status, _h, resp = call(app, "POST", "/v1/messages?stream=false", body: '{"session_id":"s-1"}')

      expect(json_body(resp)["content"]).to eq("oi")
    end

    it "reports :error overflow as error (not a truncated 200 success)" do
      events = [event(:content, { delta: "a" }), event(:error, { message: "subscription overflow" })]
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } },
                      event_stream: ServerEventStreamDouble.new(events))

      _status, _h, resp = call(app, "POST", "/v1/messages?stream=false", body: "{}")

      body = json_body(resp)
      expect(body).not_to have_key("content")
      expect(body["error"]["message"]).to eq("subscription overflow")
    end
  end

  describe "SSE (stream=true default)" do
    it "responds 200 with SSE headers and an SSEBody body" do
      app = build_app(bus: ServerBusDouble.new { { task_id: "t-1" } })

      status, headers, body = call(app, "POST", "/v1/messages", body: "{}")

      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("text/event-stream")
      expect(headers["cache-control"]).to eq("no-cache")
      expect(headers["connection"]).to eq("keep-alive")
      expect(body).to be_a(Insika::Server::SSEBody)
    end

    it "GET /v1/events subscribes with the query filters and does NOT dispatch" do
      bus = ServerBusDouble.new
      stream = ServerEventStreamDouble.new
      app = build_app(bus: bus, event_stream: stream)

      status, _h, body = call(app, "GET", "/v1/events?task_id=t-1&session_id=s-2")

      expect(status).to eq(200)
      expect(body).to be_a(Insika::Server::SSEBody)
      expect(stream.subscribes.last).to eq(task_id: "t-1", session_id: "s-2", tenant: nil) # single_tenant: no tenant scope
      expect(bus.dispatched).to be_empty
    end
  end

  describe "POST /v1/responses (OpenAI Responses adapter)" do
    def responses_body(agent: "insika:bia", user: "chat-1", input: "oi")
      JSON.generate(model: agent, user: user, stream: true, input: input)
    end

    it "no gateway_token configured -> 503 fail-closed" do
      app = build_app(config: { gateway_token: nil })
      status, = call(app, "POST", "/v1/responses", body: responses_body)
      expect(status).to eq(503)
    end

    it "wrong token -> 401" do
      app = build_app(config: { gateway_token: "sekret" })
      env = Rack::MockRequest.env_for("/v1/responses", method: "POST", input: responses_body)
      env["HTTP_AUTHORIZATION"] = "Bearer WRONG"
      status, = app.call(env)
      expect(status).to eq(401)
    end

    it "token ok + new session: creates session (id=user) and dispatches send_message; returns SSEBody" do
      bus = ServerBusDouble.new { |c| c.type == :send_message ? { task_id: "t-1" } : {} }
      app = build_app(bus: bus, session_store: ServerStoreDouble.new(nil), config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/responses", method: "POST", input: responses_body(user: "chat-9", input: "olá"))
      env["HTTP_AUTHORIZATION"] = "Bearer tok"

      status, headers, body = app.call(env)

      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("text/event-stream")
      expect(body).to be_a(Insika::Server::SSEBody)

      create = bus.dispatched.find { |c| c.type == :create_session }
      expect(create.payload).to include(id: "chat-9")
      send = bus.dispatched.find { |c| c.type == :send_message }
      expect(send.payload).to include(agent: "bia", session_id: "chat-9", message: "olá")
    end

    it "forwards explicit shared identity and original user text without changing input" do
      bus = ServerBusDouble.new { |c| c.type == :send_message ? { task_id: "t-1" } : {} }
      app = build_app(bus: bus, session_store: ServerStoreDouble.new(nil), config: { gateway_token: "tok" })
      body = JSON.generate(model: "insika:bia", user: "chat-9", input: "context plus speech",
        user_text: "speech", shared_conversation: {conversation_id: "explicit"})
      env = Rack::MockRequest.env_for("/v1/responses", method: "POST", input: body)
      env["HTTP_AUTHORIZATION"] = "Bearer tok"
      app.call(env)
      send = bus.dispatched.find { |c| c.type == :send_message }
      expect(send.payload).to include(message: "context plus speech", user_text: "speech", shared_conversation: {conversation_id: "explicit"})
    end

    it "forwards context and turn_state to send_message" do
      bus = ServerBusDouble.new { |c| c.type == :send_message ? { task_id: "t-1" } : {} }
      app = build_app(bus: bus, session_store: ServerStoreDouble.new(nil), config: { gateway_token: "tok" })
      body = JSON.generate(model: "insika:bia", user: "chat-9", input: "tem arroz?",
        context: "<vitrine_enviada/>", turn_state: "<carrinho_vazio/>")
      env = Rack::MockRequest.env_for("/v1/responses", method: "POST", input: body)
      env["HTTP_AUTHORIZATION"] = "Bearer tok"
      app.call(env)
      send = bus.dispatched.find { |c| c.type == :send_message }
      expect(send.payload).to include(context: "<vitrine_enviada/>", turn_state: "<carrinho_vazio/>")
    end

    it "existing session: does NOT create a session, only send_message" do
      record = { "id" => "chat-9" } # ServerStoreDouble#find returns truthy
      bus = ServerBusDouble.new { |c| c.type == :send_message ? { task_id: "t-1" } : {} }
      app = build_app(bus: bus, session_store: ServerStoreDouble.new(record), config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/responses", method: "POST", input: responses_body(user: "chat-9"))
      env["HTTP_AUTHORIZATION"] = "Bearer tok"

      app.call(env)

      expect(bus.dispatched.map(&:type)).to eq([:send_message])
    end

    it "invalid request (no user) -> 422" do
      app = build_app(config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/responses", method: "POST",
                                      input: JSON.generate(model: "insika:bia", input: "x"))
      env["HTTP_AUTHORIZATION"] = "Bearer tok"
      status, = app.call(env)
      expect(status).to eq(422)
    end
  end

  # The eval is a CLIENT — it never reads a store — so it needs one
  # gated read to tell "this case cannot run here" from "this case failed".
  describe "GET /v1/agents/:id (capability view)" do
    def profiles_with(profile)
      Insika::ProfileSource.coerce(profile.id => profile)
    end

    let(:profile) do
      Insika::AgentProfile.build(id: "demo-store", model: "m",
                                 tools_allow: %w[search_products search_orders],
                                 tools_deny: %w[search_orders],
                                 capabilities_declared: %w[promotions])
    end

    it "answers the two facts a case declares `requires` against" do
      status, _h, body = call(build_app(profiles: profiles_with(profile)), "GET", "/v1/agents/demo-store")

      expect(status).to eq(200)
      # deny wins, so a denied tool is NOT available — a case requiring it must skip.
      expect(json_body(body)).to eq("id" => "demo-store", "tools" => %w[search_products],
                                    "capabilities" => %w[promotions])
    end

    # THE regression this class of bug hides in. Rack hands `PATH_INFO` as
    # ASCII-8BIT, so a route param arrives BINARY; the sqlite3 driver binds a binary
    # string as a BLOB, which never matches a TEXT column. Every one of these reads
    # answered 404 on a durable deployment while every spec stayed green, because an
    # in-memory store is a Ruby Hash and a binary string is `eql?` to its UTF-8 twin.
    #
    # So this case is deliberately backed by REAL SQLite. A double or the memory
    # store would pass with the bug present, which is exactly how it shipped.
    it "finds the agent when the path arrives as ASCII-8BIT (sqlite binds binary as a BLOB)" do
      config_store = Insika::ConfigStore.new(store: Insika::Stores::SQLite.new(path: ":memory:"))
      source = Insika::StoredProfileSource.new(config_store: config_store)
      source.put(Insika::AgentProfile.build(id: "demo-store", model: "m", tools_allow: %w[search_products]))

      env = Rack::MockRequest.env_for("/v1/agents/demo-store", method: "GET")
      expect(env["PATH_INFO"].encoding).to eq(Encoding::ASCII_8BIT) # the precondition
      env["HTTP_AUTHORIZATION"] = "Bearer #{TOKEN}"
      status, _h, body = build_app(profiles: source).call(env)

      expect(status).to eq(200)
      expect(json_body(body)["tools"]).to eq(%w[search_products])
    end

    it "reports an OPEN allowlist as null, not as an empty set" do
      open = Insika::AgentProfile.build(id: "bia", model: "m")

      _s, _h, body = call(build_app(profiles: profiles_with(open)), "GET", "/v1/agents/bia")

      # [] would mean "has no tools" and would skip every case; null means "every
      # registered tool", which the client reads as "cannot rule anything out".
      expect(json_body(body)["tools"]).to be_nil
    end

    # The capability view also answers the DERIVED side-effect set — the
    # list a simulated run's eval profile must swap. It is computed from the
    # deployment's own registry (a data-tool's non-GET method is a side effect),
    # so the client never hand-maintains it.
    describe "side_effect_tools (the derived eval-profile swap list)" do
      def registry_with(tool_store)
        Insika::OverlayToolRegistry.new(base: Insika::ToolRegistry.new, tool_store: tool_store,
                                        http: Insika::HttpClient.new)
      end

      def write_tool(store, name, method)
        store.write(Insika::ToolDefinition.build(
                      name: name, description: "d",
                      request: { method: method, url: "https://example.invalid/#{name}" },
                      response: { extract: "status" }, parameters: { type: "object", properties: {} }
                    ).to_h)
      end

      it "derives the reachable side-effect tools from the registry" do
        cs = Insika::ConfigStore.new(store: Insika::Stores::Memory.new)
        store = Insika::ToolStore.new(config_store: cs)
        write_tool(store, "search_products", "GET")
        write_tool(store, "create_order", "POST")
        registry = registry_with(store)
        p = Insika::AgentProfile.build(id: "demo-store", model: "m", tools_allow: %w[search_products create_order])

        _s, _h, body = call(build_app(profiles: profiles_with(p), tool_registry: registry), "GET", "/v1/agents/demo-store")
        expect(json_body(body)["side_effect_tools"]).to eq(%w[create_order])
      end

      it "respects deny and an open allowlist" do
        cs = Insika::ConfigStore.new(store: Insika::Stores::Memory.new)
        store = Insika::ToolStore.new(config_store: cs)
        write_tool(store, "search_products", "GET")
        write_tool(store, "create_order", "POST")
        registry = registry_with(store)
        p = Insika::AgentProfile.build(id: "demo-store", model: "m",
                                       tools_allow: %w[create_order], tools_deny: %w[create_order])
        _s, _h, body = call(build_app(profiles: profiles_with(p), tool_registry: registry), "GET", "/v1/agents/demo-store")
        expect(json_body(body)["side_effect_tools"]).to eq([])
      end

      # A kit's tools are reachable on real turns, so the swap list must count them:
      # a kit-only write tool missing here lets a simulated run write for real.
      it "counts the side-effect tools the agent gets from its kits" do
        cs = Insika::ConfigStore.new(store: Insika::Stores::Memory.new)
        store = Insika::ToolStore.new(config_store: cs)
        write_tool(store, "search_products", "GET")
        write_tool(store, "create_order", "POST")
        settings = Insika::SettingsStore.new(config_store: cs)
        settings.put_kit("checkout", "tools" => %w[create_order])
        p = Insika::AgentProfile.build(id: "demo-store", model: "m", tools_allow: %w[search_products],
                                       kits: %w[checkout])
        app = build_app(profiles: profiles_with(p), tool_registry: registry_with(store), settings_store: settings)
        _s, _h, body = call(app, "GET", "/v1/agents/demo-store")
        expect(json_body(body)["side_effect_tools"]).to eq(%w[create_order])
        expect(json_body(body)["tools"]).to include("create_order")
      end

      it "omits the field when no registry is wired (view parity)" do
        _s, _h, body = call(build_app(profiles: profiles_with(profile)), "GET", "/v1/agents/demo-store")
        expect(json_body(body).key?("side_effect_tools")).to be(false)
      end
    end

    it "never leaks the profile — no prompt, no model, no guardrail config" do
      full = Insika::AgentProfile.build(id: "bia", model: "secret-model", base_prompt: "SOUL",
                                        guardrails: { "output" => true })

      _s, _h, body = call(build_app(profiles: profiles_with(full)), "GET", "/v1/agents/bia")

      expect(json_body(body).keys).to contain_exactly("id", "tools", "capabilities")
    end

    it "unknown agent -> 404" do
      status, = call(build_app(profiles: profiles_with(profile)), "GET", "/v1/agents/nope")
      expect(status).to eq(404)
    end

    it "not wired -> 404 (parity)" do
      status, = call(build_app, "GET", "/v1/agents/demo-store")
      expect(status).to eq(404)
    end

    it "is behind the gateway Bearer like every other /v1 read" do
      status, = call(build_app(profiles: profiles_with(profile)), "GET", "/v1/agents/demo-store", auth: nil)
      expect(status).to eq(401)
    end
  end

  describe "provisioning POST/DELETE /v1/agents" do
    # double provisioner: records the imported pack / the deleted id.
    class ProvisionerDouble
      attr_reader :imported, :deleted

      def import(pack) = (@imported = pack; { agent_id: pack.config[:id], created: true })
      def delete(id) = (@deleted = id; { agent_id: id, deleted: true })
    end

    def pack_body(id: "loja-7")
      JSON.generate(config: { id: id, model: "m" },
                    files: { "IDENTITY.md" => "quem sou" },
                    skills: {}, tools: [])
    end

    it "not exposed when provisioner nil -> 404" do
      status, = call(build_app, "POST", "/v1/agents", body: pack_body)
      expect(status).to eq(404)
    end

    it "no gateway_token configured -> 503 fail-closed" do
      app = build_app(provisioner: ProvisionerDouble.new, config: { gateway_token: nil })
      status, = call(app, "POST", "/v1/agents", body: pack_body)
      expect(status).to eq(503)
    end

    it "wrong token -> 401" do
      app = build_app(provisioner: ProvisionerDouble.new, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/agents", method: "POST", input: pack_body)
      env["HTTP_AUTHORIZATION"] = "Bearer WRONG"
      status, = app.call(env)
      expect(status).to eq(401)
    end

    it "token ok: builds the Pack (file keys preserved) and imports -> 200" do
      prov = ProvisionerDouble.new
      app = build_app(provisioner: prov, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/agents", method: "POST", input: pack_body(id: "loja-9"))
      env["HTTP_AUTHORIZATION"] = "Bearer tok"

      status, _h, resp = app.call(env)

      expect(status).to eq(200)
      expect(json_body(resp)).to eq("agent_id" => "loja-9", "created" => true)
      expect(prov.imported).to be_a(Insika::Pack)
      expect(prov.imported.config).to eq(id: "loja-9", model: "m")
      expect(prov.imported.files).to eq("IDENTITY.md" => "quem sou") # key did NOT become a symbol
    end

    it "DELETE /v1/agents/:id -> delete via provisioner (200)" do
      prov = ProvisionerDouble.new
      app = build_app(provisioner: prov, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/agents/loja-7", method: "DELETE")
      env["HTTP_AUTHORIZATION"] = "Bearer tok"

      status, _h, resp = app.call(env)

      expect(status).to eq(200)
      expect(prov.deleted).to eq("loja-7")
      expect(json_body(resp)).to eq("agent_id" => "loja-7", "deleted" => true)
    end

    it "import validation error -> 422 (via #call rescue)" do
      prov = ProvisionerDouble.new
      def prov.import(_p) = raise(Insika::ValidationError, "pack sem config.id")
      app = build_app(provisioner: prov, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/agents", method: "POST", input: pack_body)
      env["HTTP_AUTHORIZATION"] = "Bearer tok"
      status, = app.call(env)
      expect(status).to eq(422)
    end
  end

  describe "manifest ingestion POST /v1/tools/manifest" do
    def manifest_body
      JSON.generate(version: 1,
                    defaults: { "base_url" => "https://api.test", "path_template" => "/{endpoint}" },
                    tools: [{ "name" => "search_products", "endpoint" => "search_products",
                              "parameters" => { "type" => "object",
                                                "properties" => { "q" => { "type" => "string" } },
                                                "required" => ["q"] } }])
    end

    it "no gateway_token configured -> 503 fail-closed" do
      status, = call(build_app(config: { gateway_token: nil }), "POST", "/v1/tools/manifest", body: manifest_body)
      expect(status).to eq(503)
    end

    it "wrong token -> 401" do
      app = build_app(config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/tools/manifest", method: "POST", input: manifest_body)
      env["HTTP_AUTHORIZATION"] = "Bearer WRONG"
      status, = app.call(env)
      expect(status).to eq(401)
    end

    it "token ok: dispatches :import_tools with the RAW manifest (string keys) -> 200 report" do
      bus = ServerBusDouble.new { |_c| { version: 1, created: ["search_products"], updated: [], errors: [] } }
      app = build_app(bus: bus, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/tools/manifest", method: "POST", input: manifest_body)
      env["HTTP_AUTHORIZATION"] = "Bearer tok"

      status, _h, resp = app.call(env)

      expect(status).to eq(200)
      expect(json_body(resp)).to eq("version" => 1, "created" => ["search_products"], "updated" => [], "errors" => [])
      cmd = bus.dispatched.last
      expect(cmd.type).to eq(:import_tools)
      # JSON Schema property names preserved as STRING (not symbolized)
      expect(cmd.payload["tools"].first["parameters"]["properties"]).to have_key("q")
      expect(cmd.meta[:transport]).to eq(:http)
    end

    it "manifest structural error -> 422 (via #call rescue)" do
      bus = ServerBusDouble.new { |_c| raise(Insika::ValidationError, "manifest: 'tools' must be a list") }
      app = build_app(bus: bus, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/tools/manifest", method: "POST", input: manifest_body)
      env["HTTP_AUTHORIZATION"] = "Bearer tok"
      status, = app.call(env)
      expect(status).to eq(422)
    end
  end

  describe "live MCP ingestion POST /v1/mcp/:name/import" do
    it "no gateway_token configured -> 503 fail-closed" do
      status, = call(build_app(config: { gateway_token: nil }), "POST", "/v1/mcp/tavily/import")
      expect(status).to eq(503)
    end

    it "wrong token -> 401" do
      app = build_app(config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/mcp/tavily/import", method: "POST")
      env["HTTP_AUTHORIZATION"] = "Bearer WRONG"
      status, = app.call(env)
      expect(status).to eq(401)
    end

    it "token ok: dispatches :refresh_mcp_tools (the PR2 live registry, never the retired ingestor) with the ROUTE name -> 200 report" do
      bus = ServerBusDouble.new { |_c| { instance: "tavily", tools: [{ "name" => "search" }] } }
      app = build_app(bus: bus, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/mcp/tavily/import", method: "POST")
      env["HTTP_AUTHORIZATION"] = "Bearer tok"

      status, _h, resp = app.call(env)

      expect(status).to eq(200)
      expect(json_body(resp)).to include("instance" => "tavily")
      cmd = bus.dispatched.last
      expect(cmd.type).to eq(:refresh_mcp_tools)
      expect(cmd.payload).to eq(name: "tavily")
      expect(cmd.meta[:transport]).to eq(:http)
    end

    it "non-existent instance (NotFoundError from the handler) -> 404" do
      bus = ServerBusDouble.new { |_c| raise(Insika::NotFoundError, "instância MCP 'x' not found") }
      app = build_app(bus: bus, config: { gateway_token: "tok" })
      env = Rack::MockRequest.env_for("/v1/mcp/x/import", method: "POST")
      env["HTTP_AUTHORIZATION"] = "Bearer tok"
      status, = app.call(env)
      expect(status).to eq(404)
    end
  end

  # The CLI/DSL/Studio config surfaces all ride these same
  # routes over HTTP. GET is a direct store read (MASKED, never a Command,
  # constitutional rule); PUT/DELETE ride the `:upsert_mcp`/`:delete_mcp`
  # Commands already registered on the bus by every composition root.
  # The shared skill library, read by an external console so an operator can pick
  # skills for an agent. A catalog READ: the list is what the SkillCatalog serves
  # (Store over the seed on disk), shared scope only, never a write.
  describe "GET /v1/skills[/:slug] (shared skill library, read-only)" do
    around do |example|
      Dir.mktmpdir do |dir|
        @root = dir
        example.run
      end
    end

    let(:config_store) { Insika::ConfigStore.new(store: Insika::Stores::Memory.new) }
    let(:skill_store) { Insika::SkillStore.new(config_store: config_store) }
    let(:catalog) { Insika::SkillCatalog.new(@root, store: skill_store) }
    let(:app) { build_app(skill_catalog: catalog) }

    def skill_md(name, description, body = "body") = "---\nname: #{name}\ndescription: #{description}\n---\n#{body}\n"

    def seed(dir, content)
      FileUtils.mkdir_p(File.join(@root, dir))
      File.write(File.join(@root, dir, "SKILL.md"), content)
    end

    before do
      seed("tool-error-recovery", skill_md("tool-error-recovery", "on disk only"))
      seed("escalation-to-human", skill_md("escalation-to-human", "seed", "seed body"))
      skill_store.write("escalation-to-human", skill_md("escalation-to-human", "authored", "authored body"))
      # an agent override and an agent-private skill must never reach the library
      skill_store.write("escalation-to-human", skill_md("escalation-to-human", "override"), agent: "agent-1")
      skill_store.write("agent-only", skill_md("agent-only", "private"), agent: "agent-1")
    end

    it "lists the shared scope as the catalog serves it: disk + Store, Store wins, sorted by slug" do
      status, _h, resp = call(app, "GET", "/v1/skills")

      expect(status).to eq(200)
      expect(json_body(resp)).to eq(
        "skills" => [
          { "slug" => "escalation-to-human", "name" => "escalation-to-human", "description" => "authored" },
          { "slug" => "tool-error-recovery", "name" => "tool-error-recovery", "description" => "on disk only" }
        ]
      )
    end

    it "slug is the catalog key; name comes from the frontmatter" do
      skill_store.write("recommendation-formatting", skill_md("Recommendation formatting", "d"))

      _s, _h, resp = call(app, "GET", "/v1/skills")

      entry = json_body(resp)["skills"].find { |s| s["slug"] == "recommendation-formatting" }
      expect(entry).to eq("slug" => "recommendation-formatting", "name" => "Recommendation formatting",
                          "description" => "d")
    end

    it "an empty library is an empty list" do
      empty = Insika::SkillCatalog.new(File.join(@root, "none"))

      _s, _h, resp = call(build_app(skill_catalog: empty), "GET", "/v1/skills")

      expect(json_body(resp)).to eq("skills" => [])
    end

    it "GET /v1/skills/:slug returns the complete SKILL.md of the version the catalog serves" do
      status, _h, resp = call(app, "GET", "/v1/skills/escalation-to-human")
      expect(status).to eq(200)
      expect(json_body(resp)).to eq("content" => skill_md("escalation-to-human", "authored", "authored body"))

      status, _h, resp = call(app, "GET", "/v1/skills/tool-error-recovery")
      expect(status).to eq(200)
      expect(json_body(resp)).to eq("content" => skill_md("tool-error-recovery", "on disk only"))
    end

    it "404 {error: not_found} for a slug outside the shared scope (unknown, agent-private, a nested path)" do
      ["/v1/skills/nope", "/v1/skills/agent-only", "/v1/skills/agent-1%2Fagent-only"].each do |path|
        status, headers, resp = call(app, "GET", path)
        expect([path, status, headers["content-type"], json_body(resp)])
          .to eq([path, 404, "application/json", { "error" => "not_found" }])
      end
    end

    it "a nested path is not a skill route (the slug is ONE segment)" do
      expect(call(app, "GET", "/v1/skills/agent-1/agent-only").first).to eq(404)
    end

    it "without a valid gateway Bearer both routes answer 401" do
      %w[/v1/skills /v1/skills/tool-error-recovery].each do |path|
        expect(call(app, "GET", path, auth: nil).first).to eq(401)
        expect(call(app, "GET", path, auth: "wrong").first).to eq(401)
      end
    end

    it "is read-only: no command dispatched, no write, no explicit catalog reload" do
      bus = ServerBusDouble.new
      read_only = build_app(bus: bus, skill_catalog: catalog)
      token = config_store.version_token
      before_shared = skill_store.all
      before_agent = skill_store.all(agent: "agent-1")
      expect(catalog).not_to receive(:reload)

      call(read_only, "GET", "/v1/skills")
      call(read_only, "GET", "/v1/skills/escalation-to-human")
      call(read_only, "GET", "/v1/skills/nope")

      expect(bus.dispatched).to be_empty
      expect(config_store.version_token).to eq(token)
      expect(skill_store.all).to eq(before_shared)
      expect(skill_store.all(agent: "agent-1")).to eq(before_agent)
    end

    it "only GET is routed" do
      expect(call(app, "POST", "/v1/skills", body: "{}").first).to eq(404)
      expect(call(app, "DELETE", "/v1/skills/tool-error-recovery").first).to eq(404)
    end

    it "skill_catalog not wired -> 404 (parity)" do
      expect(call(build_app, "GET", "/v1/skills").first).to eq(404)
    end
  end

  describe "MCP config CRUD GET/PUT/DELETE /v1/mcp" do
    let(:mcp_store) { Insika::McpStore.new(config_store: Insika::ConfigStore.new(store: Insika::Stores::Memory.new)) }

    it "mcp_store not wired -> 404 (parity, same as an unwired @profiles)" do
      status, = call(build_app, "GET", "/v1/mcp")
      expect(status).to eq(404)
    end

    it "GET /v1/mcp lists every instance, MASKED" do
      mcp_store.upsert("name" => "tavily", "transport" => "http", "url" => "https://x",
                       "headers" => { "Authorization" => "Bearer real" })
      status, _h, resp = call(build_app(mcp_store: mcp_store), "GET", "/v1/mcp")
      expect(status).to eq(200)
      body = json_body(resp)
      expect(body["instances"].map { |r| r["name"] }).to eq(["tavily"])
      expect(body["instances"].first["headers"]["Authorization"]).to eq("__OCULTO__")
    end

    it "GET /v1/mcp/:name reads one instance, MASKED; a missing one -> 404" do
      mcp_store.upsert("name" => "tavily", "transport" => "http", "url" => "https://x")
      status, _h, resp = call(build_app(mcp_store: mcp_store), "GET", "/v1/mcp/tavily")
      expect(status).to eq(200)
      expect(json_body(resp)).to include("name" => "tavily", "transport" => "http")

      status, = call(build_app(mcp_store: mcp_store), "GET", "/v1/mcp/nope")
      expect(status).to eq(404)
    end

    it "PUT /v1/mcp dispatches :upsert_mcp with the parsed (symbolized) body -> 200 the record" do
      bus = ServerBusDouble.new { |_c| { "name" => "tavily", "enabled" => true } }
      app = build_app(bus: bus, mcp_store: mcp_store, config: { gateway_token: "tok" })

      status, _h, resp = call(app, "PUT", "/v1/mcp",
                              body: JSON.generate(name: "tavily", transport: "http", url: "https://x"), auth: "tok")

      expect(status).to eq(200)
      expect(json_body(resp)).to eq("name" => "tavily", "enabled" => true)
      cmd = bus.dispatched.last
      expect(cmd.type).to eq(:upsert_mcp)
      expect(cmd.payload).to eq(name: "tavily", transport: "http", url: "https://x")
      expect(cmd.meta[:transport]).to eq(:http)
    end

    it "DELETE /v1/mcp/:name dispatches :delete_mcp with the ROUTE name (not the body) -> 200 {existed}" do
      bus = ServerBusDouble.new { |_c| { existed: true } }
      app = build_app(bus: bus, mcp_store: mcp_store, config: { gateway_token: "tok" })

      status, _h, resp = call(app, "DELETE", "/v1/mcp/tavily", auth: "tok")

      expect(status).to eq(200)
      expect(json_body(resp)).to eq("existed" => true)
      cmd = bus.dispatched.last
      expect(cmd.type).to eq(:delete_mcp)
      expect(cmd.payload).to eq(name: "tavily")
    end

    it "without the gateway Bearer, every /v1/mcp route is refused (not a tenant/public surface)" do
      app = build_app(mcp_store: mcp_store)
      expect(call(app, "GET", "/v1/mcp", auth: nil).first).to eq(401)
      expect(call(app, "PUT", "/v1/mcp", body: "{}", auth: nil).first).to eq(401)
      expect(call(app, "DELETE", "/v1/mcp/tavily", auth: nil).first).to eq(401)
    end
  end

  describe "health check GET /up" do
    it "200 {status:ok} without auth and without touching the store" do
      status, headers, resp = call(build_app, "GET", "/up")
      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("application/json")
      expect(json_body(resp)).to eq("status" => "ok")
    end
  end

  describe "GET /v1/vitals " do
    def exploding_store = Class.new { def method_missing(*) = raise("store touched") }.new

    it "401 with no bearer — not a public route" do
      status, = call(build_app, "GET", "/v1/vitals", auth: nil)
      expect(status).to eq(401)
    end

    it "403 for a tenant principal — operator surface only" do
      tenant_store = Class.new do
        Record = Struct.new(:role, :tenant_id)
        def resolve(_token) = Record.new("tenant", "loja-1")
      end.new
      app = build_app(token_store: tenant_store)
      status, = call(app, "GET", "/v1/vitals", auth: "tenant-token")
      expect(status).to eq(403)
    end

    it "200 + boot_id/pid for an operator" do
      status, _h, resp = call(build_app, "GET", "/v1/vitals")
      expect(status).to eq(200)
      body = json_body(resp)
      expect(body["pid"]).to eq(Process.pid)
      expect(body).to include("boot_id", "rss_bytes", "gc", "uptime_s", "at")
    end

    it "the version gate applies" do
      status, = call(build_app, "GET", "/v1/vitals", version: "1999-01-01")
      expect(status).to eq(400)
    end

    it "reads no store" do
      app = build_app(session_store: exploding_store, task_store: exploding_store)
      status, = call(app, "GET", "/v1/vitals")
      expect(status).to eq(200)
    end
  end

  describe "onboarding surface" do
    # Duck-typed double: the app only calls these four reads.
    let(:onboarding) do
      Class.new do
        attr_reader :seen_base
        def start_md(base_url:) = (@seen_base = base_url; "# start (#{base_url})")
        def models_json(base_url:) = { base_url: base_url, thinking_levels: %w[off on] }
        def docs_index(base_url:) = [{ name: "readme", url: "#{base_url}/docs/readme.md" }]
        def doc(slug) = (slug == "readme" ? "# Insika readme" : nil)
      end.new
    end

    it "GET /start.md -> 200 raw markdown, base url from the request" do
      app = build_app(onboarding: onboarding)
      status, headers, resp = call(app, "GET", "/start.md")

      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("text/markdown; charset=utf-8")
      expect(resp.join).to eq("# start (http://example.org)")
      expect(onboarding.seen_base).to eq("http://example.org")
    end

    it "GET /models.json -> 200 application/json" do
      app = build_app(onboarding: onboarding)
      status, headers, resp = call(app, "GET", "/models.json")

      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("application/json")
      expect(json_body(resp)).to include("thinking_levels" => %w[off on])
    end

    it "GET /docs -> 200 with the doc index" do
      status, _h, resp = call(build_app(onboarding: onboarding), "GET", "/docs")
      expect(status).to eq(200)
      expect(json_body(resp)["docs"].first).to include("name" => "readme")
    end

    it "GET /docs/:name.md -> 200 raw markdown for a known doc" do
      status, headers, resp = call(build_app(onboarding: onboarding), "GET", "/docs/readme.md")

      expect(status).to eq(200)
      expect(headers["content-type"]).to eq("text/markdown; charset=utf-8")
      expect(resp.join).to eq("# Insika readme")
    end

    it "GET /docs/:name.md -> 404 for an unknown doc" do
      status, = call(build_app(onboarding: onboarding), "GET", "/docs/missing.md")
      expect(status).to eq(404)
    end

    it "GET /docs/:name (no .md) is not an onboarding route -> 404" do
      status, = call(build_app(onboarding: onboarding), "GET", "/docs/readme")
      expect(status).to eq(404)
    end

    it "config[:public_url] overrides the request base (behind a TLS proxy)" do
      app = build_app(onboarding: onboarding, config: { public_url: "https://insika.example" })
      call(app, "GET", "/start.md")
      expect(onboarding.seen_base).to eq("https://insika.example")
    end

    it "the routes are OPT-IN: with no onboarding injected they 404 (parity)" do
      app = build_app # onboarding: nil
      expect(call(app, "GET", "/start.md").first).to eq(404)
      expect(call(app, "GET", "/models.json").first).to eq(404)
      expect(call(app, "GET", "/docs").first).to eq(404)
      expect(call(app, "GET", "/docs/readme.md").first).to eq(404)
    end

    it "the surface is PUBLIC — no bearer required (like /up)" do
      app = build_app(onboarding: onboarding, config: { gateway_token: "secret" })
      expect(call(app, "GET", "/start.md").first).to eq(200)
      expect(call(app, "GET", "/models.json").first).to eq(200)
    end
  end

  describe "unknown route" do
    it "GET /nada -> 404 not found (text/plain)" do
      status, headers, resp = call(build_app, "GET", "/nada")

      expect(status).to eq(404)
      expect(headers["content-type"]).to eq("text/plain")
      expect(resp.join).to eq("not found")
    end

    it "/admin (retired) -> 404 like any other unknown route" do
      status, = call(build_app, "GET", "/admin")
      expect(status).to eq(404)
    end

    it "wrong method on a known route -> 404" do
      status, = call(build_app, "PUT", "/v1/commands/x")
      expect(status).to eq(404)
    end
  end
end
