# frozen_string_literal: true

require_relative "test_helper"
require "mailmate/mcp"
require "tmpdir"

# Tests for the in-process MCP dispatch layer: dispatch never lets an
# in-process CLI crash the loop, argv synthesis threads the documented
# options through, and — end-to-end over real pipes — compose subprocesses
# never touch the JSON-RPC transport fds.
class TestMCP < Minitest::Test
  include Mailmate::TestHelpers

  S = Mailmate::MCP

  # ---- transport resilience and version negotiation ----

  # Feeds lines to the server loop; returns the parsed responses.
  def serve(*lines)
    out = StringIO.new
    S.run(stdin: StringIO.new(lines.map { _1.is_a?(String) ? _1 : JSON.generate(_1) }.join("\n") + "\n"), stdout: out)
    out.string.lines.map { JSON.parse(_1) }
  end

  def test_a_batch_or_bare_value_is_an_invalid_request_and_the_server_keeps_going
    # Until 2.3.0 either one raised inside handle and killed the server.
    res = serve('[{"jsonrpc":"2.0","id":1,"method":"ping"}]', "42",
                { jsonrpc: "2.0", id: 2, method: "ping" })
    assert_equal [-32600, -32600], res.first(2).map { _1.dig("error", "code") }
    assert_equal({ "jsonrpc" => "2.0", "id" => 2, "result" => {} }, res.last)
  end

  def test_initialize_negotiates_the_protocol_version
    versions = %w[2025-11-25 2025-06-18 2024-11-05 2099-01-01].map do |v|
      serve({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: v } })
        .first.dig("result", "protocolVersion")
    end
    assert_equal %w[2025-11-25 2025-06-18 2024-11-05 2025-11-25], versions
  end

  def test_initialize_without_usable_params_offers_the_newest_version
    res = serve({ jsonrpc: "2.0", id: 1, method: "initialize", params: ["x"] })
    assert_equal S::PROTOCOL_VERSION, res.first.dig("result", "protocolVersion")
  end

  def test_an_unknown_tool_over_the_protocol_is_a_jsonrpc_error
    res = serve({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "nope" } })
    assert_equal(-32602, res.first.dig("error", "code"))
  end

  def test_a_handler_failure_is_an_internal_error_reply_not_a_crash
    res = S.stub(:dispatch, ->(*) { raise "boom" }) do
      serve({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "search" } },
            { jsonrpc: "2.0", id: 2, method: "ping" })
    end
    assert_equal(-32603, res.first.dig("error", "code"))
    assert_equal 2, res.last["id"]
  end

  # ---- argument validation ----
  #
  # Each case below used to run, silently doing something other than what
  # was asked. The generic per-tool, per-property coverage is in
  # test_mcp_contract.rb; these pin the behavior and the wording.

  def rejected(name, args)
    ran = false
    res = S.stub(:run_cli, ->(*) { ran = true; { content: [{ type: "text", text: "" }], isError: false } }) do
      S.dispatch(name, args)
    end
    refute ran, "#{name}(#{args.inspect}) must be rejected before any CLI runs"
    assert res[:isError], "a rejected call is a tool error the model can read and correct"
    refute res.key?(:structuredContent)
    res[:content].first[:text]
  end

  def test_a_misspelled_argument_is_rejected_with_a_suggestion
    text = rejected("search", "query" => "x", "limt" => 5)
    assert_includes text, 'unknown argument "limt" (did you mean "limit"?)'
    assert_includes text, "Valid arguments: query, fields, mailbox, limit"
  end

  def test_a_string_where_a_boolean_belongs_is_rejected_not_read_as_true
    assert_includes rejected("search", "headers_only" => "false"), '"headers_only" must be a boolean, got string "false"'
  end

  def test_a_string_where_an_integer_belongs_is_rejected_not_read_as_zero
    assert_includes rejected("search", "limit" => "ten"), '"limit" must be an integer, got string "ten"'
  end

  def test_a_value_outside_the_enum_is_rejected
    assert_includes rejected("search", "format" => "xml"), '"format" must be one of csv, json, yaml'
  end

  def test_a_missing_required_argument_is_rejected
    assert_includes rejected("message", {}), 'missing required argument "id"'
  end

  def test_array_items_are_checked
    assert_includes rejected("modify", "id" => "1", "actions" => ["read", { "x" => 1 }]),
                    '"actions" item 1 must be a string, got object'
  end

  def test_arguments_that_are_not_an_object_are_rejected
    assert_includes rejected("search", ["x"]), "arguments must be an object, got array"
  end

  def test_every_problem_is_reported_at_once
    text = rejected("search", "limt" => 5, "limit" => "x", "format" => "xml")
    assert_equal 3, text.lines.count { _1.start_with?("- ") }
  end

  def test_null_means_not_given
    seen = nil
    S.stub(:run_cli, ->(_m, argv) { seen = argv; { content: [{ type: "text", text: "" }], isError: false } }) do
      S.dispatch("search", "query" => nil, "mailbox" => nil, "limit" => 5)
    end
    assert_equal ["--limit", "5", "--stats"], seen, "a null query is the default search, not an unfiltered one"
    assert_includes rejected("message", "id" => nil), 'missing required argument "id"'
  end

  def test_a_number_is_accepted_where_a_string_is_expected
    seen = nil
    S.stub(:run_cli, ->(_m, argv) { seen = argv; { content: [{ type: "text", text: "" }], isError: false } }) do
      S.dispatch("message", "id" => 183_715)
    end
    assert_equal ["--", "183715"], seen, "ids are typed as strings and often arrive as integers"
  end

  def test_a_whole_number_float_is_an_integer
    seen = nil
    S.stub(:run_cli, ->(_m, argv) { seen = argv; { content: [{ type: "text", text: "" }], isError: false } }) do
      S.dispatch("search", "limit" => 3.0)
    end
    assert_equal ["--limit", "3", "--stats"], seen
    assert_includes rejected("search", "limit" => 3.5), '"limit" must be an integer'
  end

  # ---- dispatch resilience ----

  def test_dispatch_unknown_tool_is_an_error_not_a_raise
    res = S.dispatch("nope", {})
    assert res[:isError]
    assert_match(/Unknown tool/, res[:content].first[:text])
  end

  def test_dispatch_survives_standard_error
    S.stub(:call_search, ->(_a) { raise "boom" }) do
      res = S.dispatch("search", {})
      assert res[:isError]
      assert_match(/RuntimeError: boom/, res[:content].first[:text])
    end
  end

  def test_dispatch_survives_system_exit
    # A CLI path that calls exit/abort (e.g. a missing optional gem) must be
    # contained — SystemExit isn't a StandardError, so this is the clause that
    # keeps the persistent server alive.
    S.stub(:call_message, ->(_a) { exit 3 }) do
      res = S.dispatch("message", { "id" => "1" })
      assert res[:isError]
      assert_match(/exit\(3\)/, res[:content].first[:text])
      assert_match(/server still running/, res[:content].first[:text])
    end
  end

  # ---- argv synthesis ----

  def test_call_message_threads_markdown_flag
    captured = nil
    S.stub(:run_cli, ->(_mod, argv) { captured = argv; { content: [], isError: false } }) do
      S.call_message("id" => "123", "markdown" => true)
    end
    assert_equal ["--markdown", "--", "123"], captured
  end

  def test_call_message_omits_markdown_when_absent
    captured = nil
    S.stub(:run_cli, ->(_mod, argv) { captured = argv; { content: [], isError: false } }) do
      S.call_message("id" => "123")
    end
    assert_equal ["--", "123"], captured
  end

  def test_call_modify_check_inline_maps_to_check_flag
    captured = nil
    S.stub(:run_cli, ->(_mod, argv) { captured = argv; { content: [], isError: false } }) do
      S.call_modify("id" => "1", "actions" => ["read"], "check" => "inline")
    end
    assert_includes captured, "--check"
    refute_includes captured, "--emit-check"
  end

  def test_call_modify_check_defer_maps_to_emit_check_flag
    captured = nil
    S.stub(:run_cli, ->(_mod, argv) { captured = argv; { content: [], isError: false } }) do
      S.call_modify("id" => "1", "actions" => ["read"], "check" => "defer")
    end
    assert_includes captured, "--emit-check"
    refute_includes captured, "--check"
  end

  def test_call_modify_check_none_adds_no_verification_flag
    captured = nil
    S.stub(:run_cli, ->(_mod, argv) { captured = argv; { content: [], isError: false } }) do
      S.call_modify("id" => "1", "actions" => ["read"], "check" => "none")
    end
    refute_includes captured, "--check"
    refute_includes captured, "--emit-check"
  end

  def test_call_verify_pipes_tickets_on_stdin
    seen_stdin = nil
    mod = nil
    S.stub(:run_cli, lambda do |m, _argv|
      mod = m
      seen_stdin = $stdin.read
      { content: [], isError: false }
    end) do
      S.call_verify("tickets" => [{ "eml_id" => 1, "expectations" => [] }])
    end
    assert_equal Mailmate::CLI::Verify, mod
    assert_equal [{ "eml_id" => 1, "expectations" => [] }], JSON.parse(seen_stdin)
  end

  # ---- transport fd hygiene (end-to-end) ----

  # Regression for the 2026-08-06 body-swallowing bug: `draft`/`send` spawn
  # emate, and under the old `system(...)` spawn the child inherited the
  # process's REAL fd 0/1 — which in the stdio MCP server are the JSON-RPC
  # pipes. emate blocked reading the protocol stream and consumed the next
  # frame (a `notifications/cancelled` from a user-rejected tool call) as the
  # message body, while the composed body in the `$stdin` StringIO swap was
  # discarded. This drives the real `MCP.run` loop in a forked child whose
  # fd 0 IS the request pipe, exactly like production.
  def test_draft_body_reaches_emate_not_the_protocol_stream
    skip "fork unavailable" unless Process.respond_to?(:fork)
    Dir.mktmpdir do |dir|
      capture = File.join(dir, "capture.txt")
      fake = File.join(dir, "fake-emate")
      File.write(fake, <<~SH)
        #!/bin/sh
        { echo "ARGV: $*"; cat; } > "#{capture}"
      SH
      File.chmod(0o755, fake)

      req_rd, req_wr = IO.pipe
      res_rd, res_wr = IO.pipe
      pid = fork do
        req_wr.close
        res_rd.close
        STDIN.reopen(req_rd) # fd 0 is the JSON-RPC transport, as in production
        Mailmate::CLI::Send.send(:remove_const, :EMATE_PATH)
        Mailmate::CLI::Send.const_set(:EMATE_PATH, fake)
        S.run(stdin: $stdin, stdout: res_wr)
        exit!(0) # skip minitest's at_exit autorun in the fork
      end
      req_rd.close
      res_wr.close

      send_frame = ->(h) { req_wr.write(JSON.generate(h) + "\n") }
      send_frame.call({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} })
      send_frame.call({ jsonrpc: "2.0", id: 2, method: "tools/call",
                        params: { name: "draft", arguments: {
                          "to" => "x@y.z", "subject" => "subj", "body" => "THE REAL COMPOSED BODY"
                        } } })
      # The frame a user-cancel appends mid-call; before the fix emate
      # swallowed this line as the message body.
      send_frame.call({ jsonrpc: "2.0", method: "notifications/cancelled",
                        params: { requestId: 2, reason: "AbortError: user-cancel" } })
      req_wr.close

      responses = res_rd.read.lines.map { |l| JSON.parse(l) }
      Process.waitpid(pid)

      captured = File.read(capture)
      assert_includes captured, "THE REAL COMPOSED BODY"
      refute_match(/jsonrpc|notifications/, captured)
      # The protocol stream stayed parseable line-per-line (no emate output
      # interleaved) and the draft call was answered.
      draft_response = responses.find { |r| r["id"] == 2 }
      refute_nil draft_response, "tools/call id=2 never answered"
      refute draft_response["result"]["isError"], "draft reported an error: #{draft_response}"
    end
  end

  # ---- parent-derived compose (reply_to / reply_all_to / forward) ----
  #
  # The MCP does NOT derive anything itself — it hands the parent id to the
  # CLI, which owns the one implementation. These assert the handoff and the
  # recipient guard that replaced the schema's `required: to`.

  def compose_argv(args)
    S.send(:compose_argv, args)
  end

  def test_reply_to_is_forwarded_to_the_cli
    argv = compose_argv({ "reply_to" => "<p@example.com>", "body" => "hi" })
    assert_includes argv.each_cons(2).to_a, ["--reply-to", "<p@example.com>"]
  end

  def test_reply_all_to_and_forward_map_to_their_own_flags
    assert_includes compose_argv({ "reply_all_to" => "42" }).each_cons(2).to_a, ["--reply-all-to", "42"]
    assert_includes compose_argv({ "forward" => "42" }).each_cons(2).to_a, ["--forward", "42"]
  end

  def test_explicit_fields_still_ship_alongside_a_parent
    pairs = compose_argv({ "reply_to" => "42", "to" => "other@example.com", "subject" => "Mine" }).each_cons(2).to_a
    assert_includes pairs, ["-t", "other@example.com"]
    assert_includes pairs, ["-s", "Mine"]
    assert_includes pairs, ["--reply-to", "42"]
  end

  def test_quote_false_suppresses_the_quoted_original
    assert_includes compose_argv({ "reply_to" => "42", "quote" => false }), "--no-quote"
    refute_includes compose_argv({ "reply_to" => "42" }), "--no-quote"
  end

  # Hand-set header values still route through the shared sanitizer, so a
  # parent Message-ID carrying CR/LF can't smuggle a second header.
  def test_hand_set_threading_headers_are_sanitized
    argv = compose_argv({ "in_reply_to" => "a@b\r\nBcc: attacker@example.com" })
    header = argv[argv.index("--header") + 1]
    refute_includes header, "\n"
    refute_includes header, "\r"
  end

  # Appended after -s/--header, emate read each path as another value of
  # that flag and the attachment never reached the message (2026-10-13).
  def test_attachments_lead_the_argv_ahead_of_every_flag
    argv = compose_argv({ "to" => "a@b.c", "subject" => "S", "references" => "<r@x>", "attachments" => ["/tmp/a.pdf", "/tmp/b.jpg"] })
    assert_equal ["/tmp/a.pdf", "/tmp/b.jpg"], argv.first(2)
  end
  
  def test_a_call_with_no_recipient_and_no_parent_is_an_error
    res = S.send(:call_draft, { "subject" => "x", "body" => "y" })
    assert res[:isError], "expected isError for a recipient-less draft"
    assert_includes res[:content].first[:text], "no recipient"
  end

  def test_reply_to_satisfies_the_recipient_requirement
    assert_nil S.send(:recipient_check, { "reply_to" => "42", "body" => "y" })
  end

  # A forward derives subject and body but NOT a recipient — the whole point
  # is sending it to someone new, so `to` stays required there.
  def test_forward_without_a_recipient_is_an_error
    refute_nil S.send(:recipient_check, { "forward" => "42", "body" => "y" })
    assert_nil S.send(:recipient_check, { "forward" => "42", "to" => "new@example.com" })
  end
end

class TestMcpSearchLimitAndSort < Minitest::Test
  S = Mailmate::MCP

  def test_call_search_maps_limit_by_scan_limit_and_key_sorts_onto_the_cli
    seen = nil
    Mailmate::CLI::Search.stub(:run, ->(argv) { seen = argv; 0 }) do
      S.dispatch("search", "query" => "f bob", "limit" => 10, "limit_by" => "date:asc",
                           "scan_limit" => 500, "sort" => "from:desc")
    end
    assert_equal ["--limit", "10", "--limit-by", "date:asc", "--scan-limit", "500",
                  "--sort", "from:desc", "--stats", "--", "f bob"], seen
  end

  def test_call_search_passes_the_truncation_notice_through_on_success
    fake = lambda do |_argv|
      puts "id,date\n1,2026-01-01"
      warn "[limit] showing 1 of 2 matches (newest first by date)"
      0
    end
    res = Mailmate::CLI::Search.stub(:run, fake) { S.dispatch("search", "query" => "x", "limit" => 1) }
    text = res[:content].first[:text]
    refute res[:isError]
    assert_includes text, "1,2026-01-01"
    assert_includes text, "[stderr]\n[limit] showing 1 of 2 matches"
  end

  def test_call_search_maps_offset_and_always_asks_for_stats
    seen = nil
    Mailmate::CLI::Search.stub(:run, ->(argv) { seen = argv; 0 }) do
      S.dispatch("search", "query" => "x", "limit" => 200, "offset" => 1000)
    end
    assert_equal ["--limit", "200", "--offset", "1000", "--stats", "--", "x"], seen
  end

  # Until 2.2.2 a CSV search also sent structuredContent holding only the
  # stats. Claude Code and Claude Desktop show structuredContent INSTEAD of
  # the text, so they saw the match count and no rows (reported in
  # brianmd/mailmate#2). CSV is text, so it sends none.
  def test_csv_search_sends_no_structured_content_and_keeps_stats_in_the_text
    fake = lambda do |_argv|
      warn 'stats: {"schema":1,"matches":321,"returned":1,"scan_capped":false}'
      puts "id\n1"
      0
    end
    res = Mailmate::CLI::Search.stub(:run, fake) { S.dispatch("search", "query" => "x") }
    refute res.key?(:structuredContent)
    text = res[:content].first[:text]
    assert_includes text, "id\n1"
    assert_includes text, '"matches":321'
  end

  def test_json_search_asks_for_the_document_and_returns_it_as_both_text_and_structured_content
    seen = nil
    doc = { "schema" => 1, "stats" => { "matches" => 1 }, "fields" => ["id"], "rows" => [{ "id" => "7" }], "notices" => [] }
    fake = ->(argv) { seen = argv; puts JSON.generate(doc); 0 }
    res = Mailmate::CLI::Search.stub(:run, fake) { S.dispatch("search", "query" => "x", "format" => "json") }
    assert_equal ["--format", "json", "--", "x"], seen, "the document carries the stats, so no --stats"
    assert_equal doc, res[:structuredContent]
    assert_equal doc, JSON.parse(res[:content].first[:text]), "the text is the same object"
  end

  def test_yaml_search_is_text_only
    fake = ->(_argv) { puts "schema: 1\nrows: []"; 0 }
    res = Mailmate::CLI::Search.stub(:run, fake) { S.dispatch("search", "query" => "x", "format" => "yaml") }
    refute res.key?(:structuredContent)
    assert_includes res[:content].first[:text], "schema: 1"
  end

  def test_json_search_failure_sends_no_structured_content
    fake = ->(_argv) { warn "Unknown field(s): bogus"; 2 }
    res = Mailmate::CLI::Search.stub(:run, fake) { S.dispatch("search", "query" => "x", "format" => "json") }
    assert res[:isError]
    refute res.key?(:structuredContent)
    assert_includes res[:content].first[:text], "Unknown field(s): bogus"
  end

  def test_json_search_whose_text_is_not_a_json_object_sends_no_structured_content
    fake = ->(_argv) { puts "not json"; 0 }
    res = Mailmate::CLI::Search.stub(:run, fake) { S.dispatch("search", "query" => "x", "format" => "json") }
    refute res.key?(:structuredContent), "the text still answers; nothing would be lost"
  end
end

# A value a caller supplies must never be read as an option, by our own
# CLIs or by emate. Each case here ran, and did the wrong thing, before 2.3.0.
class TestMcpValuesAreNotOptions < Minitest::Test
  S   = Mailmate::MCP
  CLI = Mailmate::CLI

  OK = { content: [{ type: "text", text: "" }], isError: false }.freeze

  # The argv a call hands its CLI, or nil when the call is refused first.
  def argv_of(name, args)
    seen = nil
    S.stub(:run_cli, ->(_mod, argv) { seen = argv; OK }) { @result = S.dispatch(name, args) }
    seen
  end

  def test_search_with_fields_and_no_query_runs_the_default_query_not_all_mail
    assert_equal ["--stats", "--fields", "+tags"], argv_of("search", "fields" => "+tags")
  end

  def test_a_query_that_starts_with_a_dash_is_a_query
    argv = argv_of("search", "query" => "-is:unread")
    assert_equal ["--stats", "--", "-is:unread"], argv
    opts = {}
    rest = CLI::Search.build_parser(opts).parse!(argv.dup)
    assert_equal ["-is:unread"], rest, "the real parser must leave it as the search string"
    refute opts[:all]
  end

  def test_a_query_that_is_a_real_flag_is_still_a_query
    argv = argv_of("search", "query" => "--all", "fields" => "id")
    opts = {}
    assert_equal ["--all"], CLI::Search.build_parser(opts).parse!(argv.dup)
    refute opts[:all], "a query of --all used to switch --all on and search for the fields string"
  end

  def test_ids_follow_the_separator_in_every_tool
    id = "-dash@example.com"
    assert_equal ["--raw", "--", id], argv_of("message", "id" => id, "raw" => true)
    assert_equal ["--resolve", "--", id], argv_of("resolve_id", "id" => id)
    assert_equal ["--print", "--", id], argv_of("open", "id" => id, "print_only" => true)
    assert_equal ["--dry-run", "--", id, "tag", "-odd"],
                 argv_of("modify", "id" => id, "actions" => ["tag", "-odd"], "dry_run" => true)
  end

  # ---- send / draft ----

  def refused(name, args)
    assert_nil argv_of(name, { "to" => "x@example.com", "body" => "b" }.merge(args)),
               "#{name}(#{args.inspect}) must be refused before emate runs"
    assert @result[:isError]
    @result[:content].first[:text]
  end

  def test_an_attachment_cannot_smuggle_a_send_switch_into_draft
    text = refused("draft", "attachments" => ["--send-now=true"])
    assert_includes text, 'attachment "--send-now=true" must be an absolute path'
    refused("send", "attachments" => ["--send-now"])
  end

  def test_option_shaped_compose_values_are_refused
    %w[from to cc bcc subject].each do |key|
      assert_includes refused("draft", key => "--send-now=true"), "#{key.inspect} starts with \"-\""
      refused("send", key => "-x")
    end
  end

  def test_dash_led_text_that_is_not_option_shaped_is_allowed
    ["- agenda for Monday", "-5% off this week", "Re: -- signature --"].each do |subject|
      argv = argv_of("draft", "to" => "x@example.com", "body" => "b", "subject" => subject)
      assert_equal ["-t", "x@example.com", "-s", subject], argv
    end
  end

  def test_only_one_parent_may_be_given
    text = refused("send", "reply_to" => "111", "forward" => "222")
    assert_includes text, "pass only one of forward, reply_all_to, reply_to (got forward and reply_to)"
  end

  def test_a_blank_recipient_is_no_recipient
    assert_includes refused("draft", "to" => "  "), "no recipient"
    assert_includes refused("draft", "to" => "", "forward" => "42"), "no recipient"
  end

  # ---- validator edges ----

  def problems(name, args) = S.argument_problems(S::TOOLS.find { _1[:name] == name }, args)

  def test_a_float_is_not_accepted_where_a_string_is_expected
    assert_equal ['"id" must be a string, got number 4.0'], problems("message", "id" => 4.0)
    assert_empty problems("message", "id" => 4)
  end

  def test_minimums_are_enforced
    assert_equal ['"limit" must be at least 0, got -5', '"scan_limit" must be at least 1, got 0'],
                 problems("search", "limit" => -5, "scan_limit" => 0)
    assert_empty problems("search", "limit" => 0, "offset" => 0, "scan_limit" => 1)
  end

  def test_a_number_json_cannot_write_still_gets_a_readable_message
    assert_equal ['"limit" must be an integer, got number Infinity'], problems("search", "limit" => Float::INFINITY)
  end
end

# Whatever a tool prints, and whatever a client sends, the transport stays
# valid JSON and the server stays up.
class TestMcpEncodingAndTransport < Minitest::Test
  S = Mailmate::MCP

  def serve(*lines)
    out = StringIO.new
    input = lines.map { _1.is_a?(String) ? _1 : JSON.generate(_1) }.join("\n") + "\n"
    S.run(stdin: StringIO.new(input.b), stdout: out)
    out.string.lines.map { JSON.parse(_1) }
  end

  def test_binary_tool_output_becomes_valid_utf8
    fake = ->(_argv) { $stdout.binmode; $stdout.write("caf\xE9 and caf\xC3\xA9".b); 0 }
    res = Mailmate::CLI::Message.stub(:run, fake) { S.dispatch("message", "id" => "1", "raw" => true) }
    text = res[:content].first[:text]
    assert text.valid_encoding?
    assert_equal Encoding::UTF_8, text.encoding
    assert_equal "caf� and café", text, "valid UTF-8 passes through; a stray byte becomes U+FFFD"
    JSON.generate(res) # must not raise
  end

  def test_a_request_with_invalid_utf8_gets_a_reply_and_the_server_goes_on
    bad = %({"jsonrpc":"2.0","id":"\xE9","method":"ping"}).b
    res = serve(bad, { jsonrpc: "2.0", id: 2, method: "ping" })
    assert_equal ["�", 2], res.map { _1["id"] }
  end

  def test_a_tool_call_without_an_id_is_a_notification_never_run_never_answered
    ran = false
    res = S.stub(:dispatch, ->(*) { ran = true; {} }) do
      serve({ jsonrpc: "2.0", method: "tools/call", params: { name: "list_tags" } },
            { jsonrpc: "2.0", id: 1, method: "ping" })
    end
    refute ran
    assert_equal [1], res.map { _1["id"] }
  end

  def test_an_object_without_a_method_is_an_invalid_request
    res = serve("{}", { jsonrpc: "2.0", id: 1, method: "ping" })
    assert_equal(-32600, res.first.dig("error", "code"))
    assert_equal 1, res.last["id"]
  end

  def test_a_client_asking_for_2025_03_26_is_offered_the_older_version_it_also_speaks
    # 2025-03-26 obliges servers to accept batches, which this one rejects.
    offer = ->(v) { serve({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: v } }).first.dig("result", "protocolVersion") }
    assert_equal "2024-11-05", offer.("2025-03-26")
    assert_equal "2025-06-18", offer.("2025-08-01"), "the newest supported version not newer than the request"
    assert_equal "2025-11-25", offer.("2026-07-28")
    assert_equal "2025-11-25", offer.("2020-01-01"), "older than everything: the newest"
  end
end
