# frozen_string_literal: true

require "json"
require "stringio"

require "mailmate"
require "mailmate/cli/search"
require "mailmate/cli/message"
require "mailmate/cli/modify"
require "mailmate/cli/verify"
require "mailmate/cli/send"
require "mailmate/cli/draft"
require "mailmate/cli/open"
require "mailmate/cli/mailboxes"
require "mailmate/cli/tags"

module Mailmate
  # Stdio MCP server (JSON-RPC 2.0, line-delimited). Exposes the gem's CLIs —
  # search, message, modify, verify, send, draft, open, list_mailboxes,
  # list_tags, and resolve_id (`mmmessage --resolve`, which round-trips between
  # local eml-id, RFC Message-ID, and the cross-machine message:// URL).
  #
  # In-process: each tool call runs the corresponding `Mailmate::CLI::*.run`
  # method with a synthesized argv, capturing stdout/stderr from the existing
  # CLI rather than re-implementing each command. Every tool does; keep it so,
  # because test/test_mcp_contract.rb relies on it. What a result looks like
  # is docs/MCP results.md.
  module MCP
    extend self

    # Protocol revisions this server answers to, newest first. `initialize`
    # echoes the client's requested version when it is listed here (the
    # 2025-11-25 lifecycle rule). The server's behavior is the same under
    # every listed revision: what it uses (structuredContent and tool
    # titles, 2025-06-18; annotations, 2025-03-26) is extra fields an older
    # client ignores. Until 2.3.0 it answered 2024-11-05 to everyone while
    # sending 2025-06-18 fields.
    #
    # 2025-03-26 is deliberately absent: it is the one revision that
    # obliges a server to accept JSON-RPC batches, which this server
    # rejects. A client asking for it is offered 2024-11-05, the newest
    # listed revision that is not newer than its request, which a client
    # of that vintage also speaks.
    #
    # Not listed: 2026-07-28, the stateless revision with no initialize
    # handshake, which needs per-request versions, server/discover and
    # resultType. Clients still open with initialize (Claude Code 2.1.330
    # requests 2025-11-25), so this server stays in the handshake era.
    SUPPORTED_PROTOCOL_VERSIONS = %w[2025-11-25 2025-06-18 2024-11-05].freeze
    PROTOCOL_VERSION = SUPPORTED_PROTOCOL_VERSIONS.first
    SERVER_NAME      = "mailmate"

    # The requested version when supported. Otherwise the newest supported
    # version that is not newer than the request (version names are dates,
    # so they compare as strings), and the newest of all when the request
    # is not a version-shaped string or predates everything listed.
    def negotiate_protocol_version(requested)
      return requested if SUPPORTED_PROTOCOL_VERSIONS.include?(requested)
      return PROTOCOL_VERSION unless requested.is_a?(String) && requested.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      SUPPORTED_PROTOCOL_VERSIONS.find { _1 <= requested } || PROTOCOL_VERSION
    end

    # Server-level guidance returned from `initialize`. This is the gem's
    # operational doctrine — the things a caller must know to drive MailMate
    # correctly that don't fit in a single tool's description. It travels with
    # the gem so the MCP is self-sufficient (no companion skill required).
    INSTRUCTIONS = <<~INSTRUCTIONS.strip
      Read and act on MailMate's local mail store on macOS. `search`, `message`,
      `resolve_id`, and `list_*` are read-only; `send`, `draft`, `modify`, and
      `open` require MailMate to be running (they drive the app).

      Composing (send / draft)
      - Bodies are Markdown; MailMate renders them to HTML on the way out. For
        that to reach recipients, MailMate → Preferences → Composer must have
        "Preview: Display" = Always and "Replying/Forwarding HTML" = Always
        embed — otherwise recipients get plain text. These are global, one-time
        settings.
      - Set `from` explicitly. When the To: address matches one of the user's
        own accounts, MailMate may otherwise send from that account.
      - Prefer `draft` over `send` whenever the user said "don't send" / "just
        draft it" — `draft` physically cannot send, so it's the safe choice.
        `send` also opens a draft and waits unless you pass `send_now: true`.
      - Replying: pass `reply_to` (the parent's eml-id or Message-ID) and the
        threading headers, recipient and "Re:" subject are derived for you.
        `reply_all_to` replies to all; `forward` forwards (supply `to`).
        Fields you also pass explicitly win; ones you omit follow normal
        reply rules. Prefer this over hand-setting in_reply_to/references —
        a mis-built References chain sends fine and simply doesn't thread,
        and nothing in your own view reveals it. A "Re:" subject alone never
        threads. MailMate generates the outgoing Message-ID itself.
        Full rules — the References chain, the merge rule, header safety —
        are in the gem's docs/Composing and threading.md
        (github.com/brianmd/mailmate), which is canonical; this summary
        exists only so you need not follow a link mid-call.

      Modifying (modify)
      - Drives MailMate's UI via AppleScript: it briefly takes focus, calls are
        serial per app, and each call costs a few seconds (flag/tag writes are
        async). Batch multiple actions into ONE call rather than many.
      - Opening a message marks it \\Seen; read state is auto-preserved unless
        your action chain itself includes read/unread.
      - A Message-ID can live in several mailboxes (Sent + Received copies,
        Gmail label copies). When it does, the action may land on a different
        copy than the id you targeted.

      Identifiers
      - Tools accept a local eml-id (an integer; per-machine, NOT portable) or
        an RFC Message-ID (portable across machines). Use `resolve_id` to
        convert between them and to mint a cross-machine message:// URL.
    INSTRUCTIONS

    TOOLS = [
      {
        name: "search",
        title: "Search mail",
        annotations: { title: "Search mail", readOnlyHint: true },
        description: <<~DESC.strip,
          Search MailMate's .eml files using MailMate's quicksearch syntax.
          Returns column-aligned CSV by default, or one JSON/YAML document
          with `format`. Same engine as the `mmsearch` CLI.

          The only native key:value specs are the state forms below
          (is:unread, has:attachment). Other familiar foreign tokens
          (`from:bob`, `date:today`, `after:2026-08-01`, `older_than:2w`) are
          auto-translated to quicksearch, and the rewrite is announced in the
          result — that announcement means your query was translated, not
          that it failed. Unrecognized keys (`filename:pdf`, `larger:5M`) are
          searched as literal text; an empty result says so.

          #{Mailmate::SearchSyntax.reference(indent: "  ")}

          The `mailbox` arg also accepts a smart-mailbox name (e.g. Newsletters,
          Receipts, Priority) whose filter is ANDed into the search.

          Fields default to: flags date time direction party subject.
          Prefix with "+" to add to the defaults ("+tags +mailbox"); a bare
          list replaces them (id is always the first column). Meanings:
            flags      2 chars — archive-state (A archived / P primary) then
                       read-state (R read / U unread), e.g. AR, PU
            direction  → outbound / ← inbound      party  the other party
            read       R/U      archive  A/P       (standalone flag columns)
          Other fields (from/to/cc/bcc/reply-to/subject/date/time/message-id/
          path/mailbox) are the obvious header or location values.
        DESC
        inputSchema: {
          type: "object",
          properties: {
            query: {
              type: "string",
              description: "Quicksearch expression. Empty string disables filtering. Default: 'd 1d' (today).",
            },
            fields: {
              type: "string",
              description: "Space-separated columns. Prefix with '+' to add to defaults. Available: id path mailbox from to cc bcc reply-to subject date time message-id references in-reply-to direction party flags read archive tags keywords.",
            },
            mailbox: {
              type: "string",
              description: "Account, mailbox path, or smart-mailbox name. Default: all.",
            },
            limit: { type: "integer", minimum: 0, description: "Return at most N rows — the top N by limit_by (default: the N newest), taken after the full scan. Truncation is announced on stderr, which is included in the result." },
            limit_by: { type: "string", description: "Which rows limit keeps: KEY[:asc|desc], KEY any output field (bare date/time = desc, text keys = asc). Default: date:desc (the N newest)." },
            offset: { type: "integer", minimum: 0, description: "Skip the first N rows of the limit_by ordering before taking limit (rows 1001-1200 = offset 1000, limit 200). Offsets drift as mail arrives; a date term in the query (d <2026-08-25) is the stable way to page." },
            scan_limit: { type: "integer", minimum: 1, description: "Stop SCANNING after N matches, in undefined order — a speed bound for slow body scans, never a way to pick rows. Prefer limit." },
            headers_only: { type: "boolean", description: "Skip body matching (much faster on text searches)." },
            sort: { type: "string", description: "Order of the emitted rows: asc|desc|none (by date), or KEY[:asc|desc] for any output field, e.g. from, subject:desc. Ties break newest-first. Default: asc (date)." },
            european: { type: "boolean", description: "Slash dates in the query are day-first (d 9/8/2026 = Aug 9). Default: month-first American." },
            format: {
              type: "string", enum: Mailmate::CLI::Search::FORMATS,
              description: "csv (default): aligned CSV, then the stats line and any notices after [stderr]. " \
                           "json / yaml: one document {schema, stats, fields, rows: [{field: value}], notices: [...]}. " \
                           "json also returns that object as structuredContent.",
            },
          },
          additionalProperties: false,
        },
      },
      {
        name: "message",
        title: "Read message",
        annotations: { title: "Read message", readOnlyHint: true },
        description: "Read one MailMate message. Accepts either local eml-id (digits) or RFC Message-ID (with or without angle brackets). Default output: headers block (incl. any user tags) + plain-text body. For HTML-only mail (most newsletters), pass markdown:true to get clean readable markdown instead of raw HTML — strongly preferred for reading and far more token-efficient; it's a no-op on plain-text messages.",
        inputSchema: {
          type: "object",
          properties: {
            id: { type: "string", description: "eml-id (e.g. '183715') or RFC Message-ID (e.g. '<abc@example.com>')." },
            raw: { type: "boolean", description: "Return raw .eml bytes." },
            text_only: { type: "boolean", description: "Body only, no headers block." },
            markdown: { type: "boolean", description: "Render an HTML-only body as clean markdown (drops <style>/<script>, strips newsletter spacer chars). No-op for plain-text messages." },
          },
          required: ["id"],
          additionalProperties: false,
        },
      },
      {
        name: "modify",
        title: "Modify message state",
        annotations: { title: "Modify message state", readOnlyHint: false, destructiveHint: true },
        description: <<~DESC.strip,
          Apply state-change actions to a message via MailMate.
          NOTE: drives MailMate's UI via AppleScript — it briefly takes focus,
          and calls are serial per app.

          actions is a flat array; arg-taking actions consume the next item:
            ["read"]                       mark read
            ["read", "flag", "archive"]    three actions, one open/wait cycle
            ["tag", "urgent"]              add tag
            ["untag", "todo"]              remove tag
            ["move", "Archive.mailbox"]    move

          Valid actions: read unread flag unflag tag untag clear-tags archive
          junk not-junk mute delete move

          Verifying the action landed (it can't be read back from MailMate, so
          this re-reads the target eml-id's #flags index — the only way to catch
          a Message-ID that resolved to a different duplicate copy):
            check:"inline"  confirm now, before returning (failed → isError).
                            Costs a few seconds — MailMate flushes #flags ~5s
                            after acting. Use for a high-stakes single mutation.
            check:"defer"   don't wait; return a JSON check-ticket instead.
                            Collect tickets across a batch, then pass them to the
                            `verify` tool to confirm them ALL with one flush-wait
                            (the efficient choice for bulk work — 50 modifies pay
                            the ~5s latency once, not 50 times).
            check:"none"    (default) fire-and-forget.
          Location-changing chains (move/archive/delete) aren't flag-verifiable.
        DESC
        inputSchema: {
          type: "object",
          properties: {
            id: { type: "string", description: "eml-id or RFC Message-ID." },
            actions: {
              type: "array",
              items: { type: "string" },
              description: "Flat list of action tokens; arg-taking actions consume the following item.",
            },
            dry_run: { type: "boolean", description: "Print plan, don't execute." },
            verify: { type: "boolean", description: "Print the message's current flags after acting (raw probe)." },
            check: { type: "string", enum: %w[none inline defer], description: "Effect-verification mode (default none). 'inline' confirms now (slow, returns isError on failure); 'defer' returns a JSON ticket for batched verification via the `verify` tool." },
            keep_window: { type: "boolean", description: "Skip the close-window keystroke at the end." },
          },
          required: %w[id actions],
          additionalProperties: false,
        },
      },
      {
        name: "verify",
        title: "Verify modify results",
        annotations: { title: "Verify modify results", readOnlyHint: true },
        description: <<~DESC.strip,
          Batch-confirm `modify` check-tickets (from check:"defer") against the
          #flags index in ONE flush-wait. Pass the tickets you collected from a
          run of deferred modifies; this polls the index until every ticket's
          expected flag/tag/read state holds (or check_timeout elapses) and
          returns a JSON summary {checked, passed, failed, waited_seconds,
          results:[{eml_id, ok, flags, unmet}]}. isError if any ticket failed —
          a failure means that action didn't land on that eml-id (wrong
          duplicate copy, or it never registered).
        DESC
        inputSchema: {
          type: "object",
          properties: {
            tickets: {
              type: "array",
              items: { type: "object" },
              description: "The check-ticket objects returned by modify calls made with check:\"defer\".",
            },
            check_timeout: { type: "number", description: "Max seconds to wait for #flags to reflect the batch (default 8)." },
          },
          required: ["tickets"],
          additionalProperties: false,
        },
      },
      {
        name: "send",
        title: "Send mail",
        annotations: { title: "Send mail", readOnlyHint: false, destructiveHint: true },
        description: "Send mail via MailMate's `emate` (markdown body). Recipients and subject via fields; body is the markdown source. For replies, pass `reply_to` (or `reply_all_to`, or `forward`): the threading headers, recipient and subject are derived from the parent. A `Re:` subject alone does not thread. MailMate generates the outgoing Message-ID automatically.",
        inputSchema: {
          type: "object",
          properties: {
            from: { type: "string", description: "Sender identity (one of MailMate's configured addresses; see mmdiscover). If omitted, MailMate uses its default identity." },
            to: { type: "string", description: "Recipient(s), comma-separated." },
            cc: { type: "string", description: "CC recipient(s), comma-separated." },
            bcc: { type: "string", description: "BCC recipient(s), comma-separated." },
            subject: { type: "string", description: "Subject line." },
            body: { type: "string", description: "Markdown body." },
            attachments: { type: "array", items: { type: "string" }, description: "Absolute paths to files to attach." },
            reply_to: { type: "string", description: "Parent message to reply to — eml-id or RFC Message-ID. PREFER THIS over setting in_reply_to/references by hand: it derives In-Reply-To, the full References chain, the recipient and a \"Re:\" subject from the parent. Fields you also pass explicitly win; ones you omit follow normal reply rules." },
            reply_all_to: { type: "string", description: "Same as reply_to but replies to all — adds the other recipients, minus the user own identities." },
            forward: { type: "string", description: "Parent message to forward — eml-id or RFC Message-ID. Derives a \"Fwd:\" subject and the forwarded block; you supply `to`. A forward deliberately does NOT thread into the original conversation." },
            quote: { type: "boolean", description: "Include the quoted original when replying/forwarding (default true). Set false to send only your own text." },
            in_reply_to: { type: "string", description: "Message-ID of the parent message (with or without angle brackets). Sets the In-Reply-To header on the outgoing message so recipients' clients thread it correctly." },
            references: { type: "string", description: "Space-separated chain of Message-IDs (with angle brackets). Conventionally: parent's References header + parent's Message-ID. Required alongside in_reply_to for clean threading in deep chains." },
            send_now: { type: "boolean", description: "Send immediately (skip the Drafts pause)." },
          },
          required: %w[body],
          additionalProperties: false,
        },
      },
      {
        name: "draft",
        title: "Compose draft",
        annotations: { title: "Compose draft", readOnlyHint: false, destructiveHint: false },
        description: "Compose a draft via MailMate's `emate` (markdown body) — IDENTICAL to `send` but it never sends: the draft opens in MailMate and waits. There is no `send_now` option; use this whenever the instruction is 'write/compose but don't send'. For replies, pass `reply_to` (or `reply_all_to`, or `forward`): the threading headers, recipient and subject are derived from the parent. MailMate generates the outgoing Message-ID automatically.",
        inputSchema: {
          type: "object",
          properties: {
            from: { type: "string", description: "Sender identity (one of MailMate's configured addresses; see mmdiscover). If omitted, MailMate uses its default identity." },
            to: { type: "string", description: "Recipient(s), comma-separated." },
            cc: { type: "string", description: "CC recipient(s), comma-separated." },
            bcc: { type: "string", description: "BCC recipient(s), comma-separated." },
            subject: { type: "string", description: "Subject line." },
            body: { type: "string", description: "Markdown body." },
            attachments: { type: "array", items: { type: "string" }, description: "Absolute paths to files to attach." },
            reply_to: { type: "string", description: "Parent message to reply to — eml-id or RFC Message-ID. PREFER THIS over setting in_reply_to/references by hand: it derives In-Reply-To, the full References chain, the recipient and a \"Re:\" subject from the parent. Fields you also pass explicitly win; ones you omit follow normal reply rules." },
            reply_all_to: { type: "string", description: "Same as reply_to but replies to all — adds the other recipients, minus the user own identities." },
            forward: { type: "string", description: "Parent message to forward — eml-id or RFC Message-ID. Derives a \"Fwd:\" subject and the forwarded block; you supply `to`. A forward deliberately does NOT thread into the original conversation." },
            quote: { type: "boolean", description: "Include the quoted original when replying/forwarding (default true). Set false to send only your own text." },
            in_reply_to: { type: "string", description: "Message-ID of the parent message (with or without angle brackets). Sets the In-Reply-To header so recipients' clients thread it correctly." },
            references: { type: "string", description: "Space-separated chain of Message-IDs (with angle brackets). Conventionally: parent's References header + parent's Message-ID. Required alongside in_reply_to for clean threading in deep chains." },
          },
          required: %w[body],
          additionalProperties: false,
        },
      },
      {
        name: "open",
        title: "Open in MailMate",
        annotations: { title: "Open in MailMate", readOnlyHint: false, destructiveHint: false },
        description: "Open one MailMate message in MailMate's UI (activates the window). Accepts any of the id forms `resolve_id` takes. Read-side semantically, but does shift focus to MailMate.",
        inputSchema: {
          type: "object",
          properties: {
            id: { type: "string", description: "eml-id, RFC Message-ID, message://… URL, or mid:… URL." },
            print_only: { type: "boolean", description: "Return the mid: URL without invoking `open`." },
          },
          required: ["id"],
          additionalProperties: false,
        },
      },
      {
        name: "list_mailboxes",
        title: "List mailboxes",
        annotations: { title: "List mailboxes", readOnlyHint: true },
        description: "Enumerate accounts, IMAP mailboxes (with optional message counts), and smart mailboxes MailMate has defined. Account names are decoded for display (`%40` → `@`).",
        inputSchema: {
          type: "object",
          properties: {
            count: { type: "boolean", description: "Include .eml counts per IMAP mailbox (default true; pass false to skip for speed)." },
            csv:   { type: "boolean", description: "Flat CSV output (one row per mailbox); default is grouped by account." },
          },
          additionalProperties: false,
        },
      },
      {
        name: "list_tags",
        title: "List tags",
        annotations: { title: "List tags", readOnlyHint: true },
        description: "List user tags. Default: tags actually applied to messages, with usage counts (from MailMate's #flags index; system flags excluded). `defined: true`: tags MailMate has registered in Preferences → Tags (from Tags.plist).",
        inputSchema: {
          type: "object",
          properties: {
            defined: { type: "boolean", description: "Read from Tags.plist (defined tags) instead of scanning #flags (used tags)." },
          },
          additionalProperties: false,
        },
      },
      {
        name: "resolve_id",
        title: "Resolve message identifiers",
        annotations: { title: "Resolve message identifiers", readOnlyHint: true },
        description: <<~DESC.strip,
          Look up a message and return all its identifiers:
            - eml_id        local body-part id (changes per machine)
            - message_id    RFC Message-ID header (portable across machines)
            - message_url   message://%3C<MID>%3E   — cross-machine reference
            - mid_url       mid:%3C<MID>%3E         — drives MailMate locally

          Accepts: eml-id, Message-ID (with/without angle brackets), or message:// URL.
          Use to mint a portable reference from a local eml-id, or to find the
          local eml-id given a Message-ID copied from another machine.
        DESC
        inputSchema: {
          type: "object",
          properties: {
            id: { type: "string", description: "eml-id, Message-ID, or message:// URL." },
          },
          required: ["id"],
          additionalProperties: false,
        },
      },
    ].freeze

    def run(stdin: $stdin, stdout: $stdout)
      stdin.binmode
      stdout.binmode
      stdout.sync = true
      # Settle the first-run config notice now, on the server's own stderr.
      # Left to fire lazily, it landed inside the first tool call's result.
      Mailmate.ensure_configured!(stdin: stdin)
      loop do
        line = stdin.gets
        break if line.nil?
        line = utf8(line).strip
        next if line.empty?
        begin
          msg = JSON.parse(line)
        rescue JSON::ParserError => e
          write(stdout, jsonrpc_error(nil, -32700, "Parse error: #{e.message}"))
          next
        end
        # A batch (JSON array) or a bare value is valid JSON but not a
        # request. It used to reach handle, raise there, and kill the
        # server, taking every tool away for the rest of the session.
        unless msg.is_a?(Hash)
          what = msg.is_a?(Array) ? "JSON-RPC batches are not supported" : "expected a JSON object"
          write(stdout, jsonrpc_error(nil, -32600, "Invalid Request: #{what}"))
          next
        end
        handle(msg, stdout)
      end
      0
    end

    TOOL_NAMES = TOOLS.map { _1[:name] }.freeze

    def handle(msg, stdout)
      method = msg["method"]
      id     = msg["id"]
      params = msg["params"].is_a?(Hash) ? msg["params"] : {}
      unless method.is_a?(String)
        write(stdout, jsonrpc_error(id, -32600, "Invalid Request: no method"))
        return
      end
      # A message without an id is a notification: never answered, and
      # never a reason to run a tool.
      return unless msg.key?("id")

      case method
      when "initialize"
        write(stdout, jsonrpc_result(id, {
          protocolVersion: negotiate_protocol_version(params["protocolVersion"]),
          capabilities:    { tools: {} },
          serverInfo:      { name: SERVER_NAME, version: Mailmate::VERSION },
          instructions:    INSTRUCTIONS,
        }))
      when "notifications/initialized", "notifications/cancelled"
        # notifications — no response
      when "tools/list"
        write(stdout, jsonrpc_result(id, { tools: TOOLS }))
      when "tools/call"
        # An unknown tool is a protocol error (2025-11-25, server/tools);
        # a tool that ran and failed is a result with isError.
        unless TOOL_NAMES.include?(params["name"])
          write(stdout, jsonrpc_error(id, -32602, "Unknown tool: #{params["name"].inspect}"))
          return
        end
        # Omitted (or null) arguments mean none; anything else that is not
        # an object is rejected by dispatch's argument check.
        args = params["arguments"].nil? ? {} : params["arguments"]
        write(stdout, jsonrpc_result(id, dispatch(params["name"], args)))
      when "ping"
        write(stdout, jsonrpc_result(id, {}))
      else
        # Unknown method — error if it has an id (request), drop if not.
        write(stdout, jsonrpc_error(id, -32601, "Method not found: #{method}")) unless id.nil?
      end
    rescue StandardError => e
      # Last line of defense for the persistent server: a request that
      # breaks the handler gets an error reply, and the loop goes on.
      write(stdout, jsonrpc_error(id, -32603, "Internal error: #{e.class}: #{e.message}")) unless id.nil?
    end

    def dispatch(name, args)
      if (tool = TOOLS.find { _1[:name] == name })
        problems = argument_problems(tool, args)
        return invalid_arguments(tool, problems) unless problems.empty?
        # null means "not given", for every tool and every argument.
        args = args.compact
      end
      case name
      when "search"         then call_search(args)
      when "message"        then call_message(args)
      when "modify"         then call_modify(args)
      when "verify"         then call_verify(args)
      when "send"           then call_send(args)
      when "draft"          then call_draft(args)
      when "open"           then call_open(args)
      when "list_mailboxes" then call_list_mailboxes(args)
      when "list_tags"      then call_list_tags(args)
      when "resolve_id"     then call_resolve(args)
      else                       text_error("Unknown tool: #{name}")
      end
    rescue StandardError => e
      text_error("#{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}")
    rescue SystemExit => e
      # A CLI path that calls exit/abort (e.g. a missing optional gem) must
      # not take down the persistent server — surface it as a tool error and
      # keep the loop alive. SystemExit isn't a StandardError, so it needs
      # its own clause.
      text_error("Tool '#{name}' called exit(#{e.status}) — treated as failure, server still running.")
    end

    # ---- argument validation ----------------------------------------------
    #
    # Every call is checked against the tool's own inputSchema before any
    # handler runs, so the schema is the contract and not a suggestion.
    # Without this the handlers read the keys they know and ignore the rest:
    # a misspelled `limt: 5` ran an unlimited search, `headers_only: "false"`
    # (a string, so truthy) turned the flag ON, and `limit: "ten"` became
    # `--limit 0`, each without a word. A rejected call is a result with
    # isError (2025-11-25: input validation errors are tool execution
    # errors, so the model sees the message and can correct the call).
    #
    # Covers what these schemas use: required, additionalProperties: false,
    # type, enum, minimum, and array items. Two deliberate leniencies, both
    # lossless: null means "not given", and an integer is accepted where a
    # string is expected (ids are schema-typed as strings and often arrive
    # as integers).

    # Returns a list of problem strings; empty when the arguments are valid.
    def argument_problems(tool, args)
      return ["arguments must be an object, got #{json_type(args)}"] unless args.is_a?(Hash)

      schema = tool[:inputSchema]
      props  = (schema[:properties] || {}).transform_keys(&:to_s)
      given  = args.reject { |_, v| v.nil? }
      problems = []

      Array(schema[:required]).map(&:to_s).each do |key|
        problems << "missing required argument #{key.inspect}" unless given.key?(key)
      end
      given.each do |key, value|
        if (prop = props[key.to_s])
          problem = value_problem(prop, value)
          problems << "#{key.to_s.inspect} #{problem}" if problem
        elsif schema[:additionalProperties] == false
          hint = closest_name(key.to_s, props.keys)
          problems << "unknown argument #{key.to_s.inspect}#{hint && " (did you mean #{hint.inspect}?)"}"
        end
      end
      problems
    end

    # nil when `value` satisfies `schema`, else what is wrong with it.
    def value_problem(schema, value)
      ok =
        case schema[:type]
        when "string"  then value.is_a?(String) || value.is_a?(Integer)
        when "boolean" then value == true || value == false
        when "integer" then value.is_a?(Integer) || (value.is_a?(Float) && value.finite? && value == value.floor)
        when "number"  then value.is_a?(Numeric)
        when "array"   then value.is_a?(Array)
        when "object"  then value.is_a?(Hash)
        else true
        end
      return "must be #{article(schema[:type])}, got #{json_type(value)} #{show(value)}" unless ok

      if schema[:enum] && !schema[:enum].include?(value)
        return "must be one of #{schema[:enum].join(", ")}, got #{show(value)}"
      end
      if schema[:minimum] && value < schema[:minimum]
        return "must be at least #{schema[:minimum]}, got #{show(value)}"
      end
      if schema[:type] == "array" && schema[:items]
        value.each_with_index do |item, i|
          problem = value_problem(schema[:items], item)
          return "item #{i} #{problem}" if problem
        end
      end
      nil
    end

    def article(type) = "#{%w[integer array object].include?(type) ? "an" : "a"} #{type}"

    # A value as shown in an error message. Infinity and NaN are numbers
    # JSON cannot write, so fall back to Ruby's spelling for them.
    def show(value) = (JSON.generate(value) rescue value.inspect)[0, 60]

    def json_type(value)
      case value
      when nil         then "null"
      when true, false then "boolean"
      when Integer     then "integer"
      when Numeric     then "number"
      when String      then "string"
      when Array       then "array"
      when Hash        then "object"
      else value.class.name
      end
    end

    # The valid name a misspelling most likely meant, or nil. did_you_mean
    # ships with Ruby; if a stripped-down runtime lacks it, skip the hint.
    def closest_name(name, candidates)
      return nil unless defined?(DidYouMean::SpellChecker)
      DidYouMean::SpellChecker.new(dictionary: candidates).correct(name).first
    end

    def invalid_arguments(tool, problems)
      valid = (tool[:inputSchema][:properties] || {}).keys
      text_error("Invalid arguments for #{tool[:name]}; nothing was run.\n" \
                 "#{problems.map { "- #{_1}" }.join("\n")}\n" \
                 "Valid arguments: #{valid.empty? ? "(none)" : valid.join(", ")}")
    end

    # ---- tool handlers ----------------------------------------------------

    def call_search(args)
      argv = []
      argv.push("--mailbox", args["mailbox"].to_s)   if args["mailbox"]
      argv.push("--limit",      args["limit"].to_i.to_s)      if args["limit"]
      argv.push("--limit-by",   args["limit_by"].to_s)        if args["limit_by"]
      argv.push("--scan-limit", args["scan_limit"].to_i.to_s) if args["scan_limit"]
      argv.push("--offset",     args["offset"].to_i.to_s)     if args["offset"]
      argv.push("--headers-only")                    if args["headers_only"]
      argv.push("--sort",    args["sort"].to_s)      if args["sort"]
      argv.push("--european")                        if args["european"]
      # CSV (the default) always asks for the stats line: it carries the
      # true match total and the truncation facts as one JSON object, in
      # place of the prose notices. json/yaml documents carry the stats
      # themselves.
      format = (args["format"] || "csv").to_s
      if format == "csv"
        argv.push("--stats")
      else
        argv.push("--format", format)
      end
      # Fields go by flag and the query is passed only when given, so a
      # call with `fields` and no `query` gets the CLI's default query
      # (today). It used to send "" as the query, which searched ALL mail.
      argv.push("--fields", args["fields"].to_s) if args["fields"]
      argv.push(*positional(args["query"])) if args.key?("query")
      res = run_cli(Mailmate::CLI::Search, argv)
      attach_structured_content!(res) if format == "json"
      res
    end

    # The rule every tool result follows (docs/MCP results.md): the text is
    # always the complete answer in the format the caller asked for, and
    # structuredContent is sent ONLY when that format is JSON, as the very
    # same object. Clients pick one of the two to show, and which one is
    # theirs to decide: Claude Code and Claude Desktop show only
    # structuredContent when it is present, so a structured result that
    # held less than the text (search's stats-only object, 2.1.0 to 2.2.2)
    # hid every row from them. Errors carry no structuredContent; clients
    # show the text of an error result.
    def attach_structured_content!(res)
      return res if res[:isError]
      doc = (JSON.parse(res[:content].first[:text]) rescue nil)
      res[:structuredContent] = doc if doc.is_a?(Hash)
      res
    end

    # Caller-supplied positionals (a query, an id, action words) always
    # follow a "--", which ends option parsing. Without it a value that
    # starts with "-" was parsed as an option: the documented negation
    # `-is:unread` failed as "invalid option", a query of `-a` silently
    # became --all, and a Message-ID such as `-abc@example.com` (they
    # exist) could not be read at all. Flags therefore go BEFORE this.
    def positional(*values)
      ["--", *values.map(&:to_s)]
    end

    def call_message(args)
      argv = []
      argv << "--raw"       if args["raw"]
      argv << "--text-only" if args["text_only"]
      argv << "--markdown"  if args["markdown"]
      argv.push(*positional(args["id"]))
      run_cli(Mailmate::CLI::Message, argv)
    end

    def call_modify(args)
      argv = []
      argv << "--dry-run"     if args["dry_run"]
      argv << "--verify"      if args["verify"]
      case args["check"]
      when "inline" then argv << "--check"
      when "defer"  then argv << "--emit-check"
      end
      argv << "--keep-window" if args["keep_window"]
      argv.push(*positional(args["id"], *Array(args["actions"])))
      run_cli(Mailmate::CLI::Modify, argv)
    end

    # Batch-verify deferred check-tickets. Tickets arrive as JSON objects;
    # pipe them to mm-verify on stdin (the same array-or-NDJSON it reads
    # from the CLI).
    def call_verify(args)
      argv = []
      argv.push("--check-timeout", args["check_timeout"].to_s) if args["check_timeout"]
      payload = JSON.generate(Array(args["tickets"]))
      with_stdin(payload) { run_cli(Mailmate::CLI::Verify, argv) }
    end

    # `to` and `subject` used to be schema-required, which stopped working the
    # moment a parent could supply them. JSON Schema can't say "required
    # unless another field is present", so the check moved here — dropping it
    # entirely would let a `to`-less call through to open an empty composer.
    def recipient_check(args)
      given = ->(key) { !args[key].to_s.strip.empty? }
      return nil if given.("to") || given.("reply_to") || given.("reply_all_to")

      text_error("no recipient: pass `to`, or `reply_to`/`reply_all_to` to derive it from the parent. " \
                 "(`forward` derives the subject and body but not the recipient — pass `to` with it.)")
    end

    PARENT_FLAGS = { "forward" => "--forward", "reply_all_to" => "--reply-all-to", "reply_to" => "--reply-to" }.freeze
    EMATE_VALUES = %w[from to cc bcc subject].freeze
    # What emate's parser (CLI11) takes for an option and not a value: a
    # dash or two, then something that is not a space or the start of a
    # number. "- agenda" and "-5% off" are values; "-x" and "--send-now=1"
    # are options.
    OPTION_LIKE = /\A--?[^\s\d.-]/.freeze

    # Everything wrong with a compose call that the schema cannot express,
    # as an error result, or nil. The argv built from these arguments is
    # handed to emate, where ANY token that looks like an option is read as
    # one, wherever it sits. An attachment of "--send-now=true" was
    # therefore a send switch that the draft tool's exact-match guard did
    # not see; "--header" or "--encrypt" in a subject would be read the
    # same way. Such a value has never worked as a value, so refusing it
    # loses nothing.
    def compose_check(args)
      problems = []
      parents = PARENT_FLAGS.keys.select { args[_1] }
      problems << "pass only one of #{PARENT_FLAGS.keys.join(", ")} (got #{parents.join(" and ")})" if parents.size > 1
      EMATE_VALUES.each do |key|
        next unless args[key].to_s.match?(OPTION_LIKE)
        problems << "#{key.inspect} starts with \"-\", which MailMate's emate reads as an option, not a value"
      end
      Array(args["attachments"]).each do |path|
        next if path.to_s.start_with?("/")
        problems << "attachment #{path.to_s.inspect} must be an absolute path (starting with \"/\")"
      end
      return recipient_check(args) if problems.empty?

      text_error("Invalid arguments; nothing was composed.\n#{problems.map { "- #{_1}" }.join("\n")}")
    end

    def call_send(args)
      (err = compose_check(args)) and return err

      argv = compose_argv(args)
      argv << "--send-now" if args["send_now"]
      with_stdin(args["body"].to_s) { run_cli(Mailmate::CLI::Send, argv) }
    end

    # `draft` mirrors `send` but never sends — it has no send_now option and
    # routes through CLI::Draft, which refuses `--send-now` outright.
    def call_draft(args)
      (err = compose_check(args)) and return err

      argv = compose_argv(args)
      with_stdin(args["body"].to_s) { run_cli(Mailmate::CLI::Draft, argv) }
    end

    # Shared message-composition argv for both send and draft (everything bar
    # the body, which is piped on stdin, and the send-only `--send-now`).
    def compose_argv(args)
      # Attachments FIRST. emate reads every bare path after a multi-value
      # flag (-s, --header, …) as another value of that flag, so appended
      # after them they were silently lost. See CLI::Send#emate_args.
      argv = Array(args["attachments"]).map(&:to_s)
      argv.push("-f", args["from"].to_s)    if args["from"]
      argv.push("-t", args["to"].to_s)      if args["to"]
      argv.push("-c", args["cc"].to_s)      if args["cc"]
      argv.push("-b", args["bcc"].to_s)     if args["bcc"]
      argv.push("-s", args["subject"].to_s) if args["subject"]
      # Both values come from ANOTHER message, so both go through the shared
      # sanitizer — see Mailmate::HeaderValue for why this is not open-coded.
      argv.push("--header", "In-Reply-To: #{Mailmate::HeaderValue.bracket_message_id(args["in_reply_to"])}") if args["in_reply_to"]
      argv.push("--header", "References: #{Mailmate::HeaderValue.sanitize(args["references"])}")             if args["references"]
      # Parent-derived compose: hand the id to the CLI rather than deriving
      # here. `reply_to` is what a caller should reach for over hand-setting
      # in_reply_to/references — it builds the References chain from the
      # parent, the step that is easy to get subtly wrong and impossible to
      # notice afterwards (a mis-built chain sends fine and simply doesn't
      # thread).
      # compose_check has already refused a call naming two parents.
      if (key = PARENT_FLAGS.keys.find { args[_1] })
        argv.push(PARENT_FLAGS[key], args[key].to_s)
        argv << "--no-quote" if args["quote"] == false
      end
      argv
    end

    def call_open(args)
      argv = []
      argv << "--print" if args["print_only"]
      argv.push(*positional(args["id"]))
      run_cli(Mailmate::CLI::Open, argv)
    end

    def call_list_mailboxes(args)
      argv = []
      argv << "--no-count" if args.key?("count") && !args["count"]
      argv << "--csv"      if args["csv"]
      run_cli(Mailmate::CLI::Mailboxes, argv)
    end

    def call_list_tags(args)
      argv = []
      argv << "--defined" if args["defined"]
      run_cli(Mailmate::CLI::Tags, argv)
    end

    # `mmmessage --resolve`, verbatim. Its answer is always JSON, so it
    # follows the JSON half of the result rule (see attach_structured_content!).
    def call_resolve(args)
      attach_structured_content!(run_cli(Mailmate::CLI::Message, ["--resolve", *positional(args["id"])]))
    end

    # ---- protocol helpers -------------------------------------------------

    def run_cli(mod, argv)
      out, err, code = with_captured_io { mod.run(argv) }
      text = +""
      text << out unless out.empty?
      unless err.empty?
        text << "\n" unless text.empty?
        text << "[stderr]\n" << err
      end
      text = "(no output)" if text.empty?
      { content: [{ type: "text", text: utf8(text) }], isError: code != 0 }
    end

    # A JSON string must be valid UTF-8, and CLI output is not always:
    # `mmmessage --raw` switches the capture to binary, and mail carries
    # stray Latin-1 bytes. Unscrubbed, such a result could not be
    # serialized at all and the call failed with a protocol error. Valid
    # UTF-8 passes through untouched; any other byte becomes U+FFFD.
    def utf8(text)
      text = text.dup.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : text.scrub("�")
    end

    def with_captured_io
      old_out, old_err = $stdout, $stderr
      $stdout = StringIO.new
      $stderr = StringIO.new
      code = yield
      [$stdout.string, $stderr.string, code.is_a?(Integer) ? code : 0]
    ensure
      $stdout = old_out
      $stderr = old_err
    end

    def with_stdin(text)
      old = $stdin
      $stdin = StringIO.new(text)
      yield
    ensure
      $stdin = old
    end

    def text_error(msg)
      { content: [{ type: "text", text: msg }], isError: true }
    end

    def jsonrpc_result(id, result)
      { jsonrpc: "2.0", id: id, result: result }
    end

    def jsonrpc_error(id, code, message)
      { jsonrpc: "2.0", id: id, error: { code: code, message: message } }
    end

    def write(stdout, obj)
      line =
        begin
          JSON.generate(obj)
        rescue StandardError => e
          # Never let an unserializable reply take the server down.
          JSON.generate(jsonrpc_error(nil, -32603, "Internal error: reply could not be serialized (#{e.class})"))
        end
      stdout.write(line + "\n")
      stdout.flush
    end

  end
end
