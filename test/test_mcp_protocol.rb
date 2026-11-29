# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "tmpdir"
require "fileutils"
require "json"
require "yaml"

# The client's-eye view: start the real exe/mailmate-mcp, speak JSON-RPC to
# it over stdio against a throwaway mail store, and check what comes back.
# The other MCP tests call the adapter in-process; this is the only one that
# sees the bytes a client sees, which is where the 2.1.0 to 2.2.2 search bug
# lived (structuredContent holding less than the text, so clients that show
# only structuredContent saw no rows).
#
# The rule every result must follow (docs/MCP results.md): the text is the
# complete answer; structuredContent, when present, is the same object as
# the text parsed as JSON; errors never carry it.
#
# Only read-side tools are called: send, draft, modify and open drive the
# MailMate app.
class TestMcpProtocol < Minitest::Test
  EXE = File.expand_path("../exe/mailmate-mcp", __dir__)

  def setup
    @dir = Dir.mktmpdir("mm-mcp-protocol")
    inbox = File.join(@dir, "store", "Messages.noindex", "IMAP", "acct", "INBOX.mailbox", "Messages")
    FileUtils.mkdir_p(inbox)
    FileUtils.mkdir_p(File.join(@dir, "home")) # keeps ~/.config/mailmate/config.yml out of it
    (1..3).each do |i|
      File.write(File.join(inbox, "#{i}.eml"),
                 "From: alice@example.com\nTo: me@example.com\nSubject: hello #{i}\n" \
                 "Date: Thu, 1 Jan 2026 12:0#{i}:00 +0000\nMessage-ID: <m#{i}@example.com>\n\nbody #{i}\n")
    end
    # A message with a stray Latin-1 byte, as real mail has.
    File.binwrite(File.join(inbox, "4.eml"), "From: a@example.com\nSubject: latin\n\ncaf\xE9 au lait\n".b)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  CALLS = {
    "csv"        => ["search", { "query" => "", "fields" => "id" }],
    "json"       => ["search", { "query" => "", "fields" => "id", "format" => "json" }],
    "yaml"       => ["search", { "query" => "", "fields" => "id", "format" => "yaml" }],
    "translated" => ["search", { "query" => "in:inbox", "fields" => "id", "format" => "json" }],
    "bad_field"  => ["search", { "query" => "", "fields" => "id bogus", "format" => "json" }],
    "message"    => ["message", { "id" => "2" }],
    "resolve"    => ["resolve_id", { "id" => "3" }], # by Message-ID needs the index this store lacks
    "resolve404" => ["resolve_id", { "id" => "99" }],
    "mailboxes"  => ["list_mailboxes", {}],
    "tags"       => ["list_tags", {}],
    "raw_latin1" => ["message", { "id" => "4", "raw" => true }],
    "unknown"    => ["no_such_tool", {}],
    "misspelled" => ["search", { "query" => "", "limt" => 1 }],
  }.freeze

  # Starts the server once, sends initialize, tools/list and every CALL,
  # and returns { "initialize" => result, "tools/list" => result, name => result }.
  # A JSON-RPC error response appears as { "error" => {...} } in place of a result.
  def converse(protocol_version: "2025-11-25", calls: CALLS)
    requests = [
      { jsonrpc: "2.0", id: 0, method: "initialize",
        params: { protocolVersion: protocol_version, capabilities: {}, clientInfo: { name: "test", version: "0" } } },
      { jsonrpc: "2.0", method: "notifications/initialized" },
      { jsonrpc: "2.0", id: 1, method: "tools/list" },
    ]
    calls.each_with_index do |(_, (tool, args)), i|
      requests << { jsonrpc: "2.0", id: i + 2, method: "tools/call", params: { name: tool, arguments: args } }
    end
    env = { "HOME" => File.join(@dir, "home"), "MAILMATE_APP_SUPPORT_DIR" => File.join(@dir, "store"),
            "MAILMATE_DISPLAY_TIMEZONE" => "+00:00" }
    out, err, status = Open3.capture3(env, RbConfig.ruby, EXE,
                                      stdin_data: requests.map { JSON.generate(_1) }.join("\n") + "\n")
    assert status.success?, "server exited #{status.exitstatus}: #{err}"

    responses = out.lines.map do |line|
      JSON.parse(line)
    rescue JSON::ParserError
      flunk "stdout carried a non-JSON-RPC line, which corrupts the transport: #{line.inspect}"
    end
    assert_equal requests.count { _1[:id] }, responses.size, "one response per request, none for notifications"

    by_id = responses.to_h { |r| [r["id"], r["result"] || { "error" => r["error"] }] }
    names = ["initialize", "tools/list", *calls.keys]
    @server_stderr = err
    names.each_with_index.to_h { |n, i| [n, by_id.fetch(i)] }
  end

  def text_of(result) = result["content"].map { _1["text"] }.join

  def test_initialize_echoes_a_supported_version_and_offers_the_newest_otherwise
    assert_equal "2025-11-25", converse["initialize"]["protocolVersion"]
    assert_equal "2025-06-18", converse(protocol_version: "2025-06-18")["initialize"]["protocolVersion"]
    assert_equal "2025-11-25", converse(protocol_version: "2099-01-01")["initialize"]["protocolVersion"]
  end

  def test_every_result_follows_the_text_and_structured_content_rule
    results = converse
    CALLS.each_key do |name|
      r = results[name]
      next if r.key?("error") # a protocol error, not a tool result
      assert_kind_of Array, r["content"], "#{name}: content must be an array"
      assert(r["content"].all? { _1["type"] == "text" }, "#{name}: text content only")
      next unless r.key?("structuredContent")

      refute r["isError"], "#{name}: an error result must not carry structuredContent (clients show its text)"
      assert_kind_of Hash, r["structuredContent"], "#{name}: structuredContent must be an object"
      text_object = (JSON.parse(text_of(r)) rescue nil)
      refute_nil text_object,
                 "#{name}: sent structuredContent alongside non-JSON text; a client showing only " \
                 "structuredContent loses whatever the text says that it doesn't"
      assert_equal r["structuredContent"], text_object,
                   "#{name}: structuredContent must be the text's own object, no more and no less"
    end
  end

  def test_no_tool_declares_an_output_schema
    # A declared outputSchema obliges the server to send structuredContent
    # on EVERY result of that tool, which a csv search deliberately doesn't.
    tools = converse["tools/list"]["tools"]
    assert_operator tools.size, :>=, 10
    assert_empty tools.select { _1.key?("outputSchema") }.map { _1["name"] }
  end

  def test_search_formats_as_a_client_sees_them
    results = converse

    csv = results["csv"]
    refute csv.key?("structuredContent"), "csv is text only"
    assert_match(/^1\s*$/, text_of(csv))
    assert_includes text_of(csv), '"matches":4', "the stats line rides in the text"

    json = results["json"]["structuredContent"]
    assert_equal %w[1 2 3 4], json["rows"].map { _1["id"] }.sort
    assert_equal 4, json["stats"]["matches"]

    yaml = results["yaml"]
    refute yaml.key?("structuredContent"), "yaml is text only"
    assert_equal json, YAML.safe_load(text_of(yaml)), "yaml and json are one object"

    notices = results["translated"]["structuredContent"]["notices"]
    assert(notices.any? { _1.include?("in:inbox") }, "the translation notice must survive into structuredContent")

    bad = results["bad_field"]
    assert bad["isError"]
    assert_includes text_of(bad), "Unknown field(s): bogus"
  end

  def test_the_other_read_tools_answer
    results = converse
    assert_includes text_of(results["message"]), "subject:    hello 2"
    assert_equal 3, results["resolve"]["structuredContent"]["eml_id"]
    assert_equal "acct/INBOX.mailbox", results["resolve"]["structuredContent"]["mailbox"]
    assert results["resolve404"]["isError"]
    assert_includes text_of(results["mailboxes"]), "INBOX"
    refute results["tags"]["isError"], text_of(results["tags"])
    assert_equal(-32602, results["unknown"].dig("error", "code"), "an unknown tool is a protocol error (2025-11-25)")
    raw = results["raw_latin1"]
    refute raw.key?("error"), "bytes that are not UTF-8 must still come back as a result"
    assert_includes text_of(raw), "caf� au lait"
    bad = results["misspelled"]
    assert bad["isError"], "a bad argument is a tool error the model can read (2025-11-25), not a protocol error"
    assert_includes text_of(bad), 'unknown argument "limt" (did you mean "limit"?)'
  end
  # The test store's HOME has no ~/.config/mailmate/config.yml, so the
  # one-time "no config" notice fires. It used to land in whichever tool
  # call came first; on resolve_id that made the text stop being JSON and
  # cost the result its structuredContent. It belongs on the server's own
  # stderr, so the first call is as clean as any other.
  def test_the_first_call_of_a_fresh_server_is_as_clean_as_any_other
    results = converse(calls: { "resolve" => ["resolve_id", { "id" => "3" }] })
    assert_equal 3, results["resolve"]["structuredContent"]["eml_id"]
    assert_equal results["resolve"]["structuredContent"], JSON.parse(text_of(results["resolve"]))
    assert_includes @server_stderr, "no config at"
  end
end
