# MCP results

**This is the canonical description of what `mailmate-mcp` tool results look like.** The MCP code (`attach_structured_content!` in `lib/mailmate/mcp.rb`), the README, and the tool descriptions point here rather than restating it.

## The rule

1. **The text is always the complete answer**, in the format the caller asked for.
2. **`structuredContent` is sent only when that answer is JSON**, and it is the same object as the text parsed as JSON. Today that is `search` with `format: "json"`, and `resolve_id`.
3. **Errors never carry `structuredContent`.**
4. **No tool declares an `outputSchema`.** Declaring one obliges the server to send `structuredContent` on every result of that tool, which a CSV search deliberately does not.

The caller chooses the format with an argument, such as `search`'s `format: csv | json | yaml`. That argument means the same thing as the matching CLI flag (`mmsearch --format`). The server never looks at which client is calling.

## Why

An MCP result can carry two copies of its answer, the `content` text and `structuredContent`. **Clients pick one of the two to show, and the server cannot control which.** Measured on 2026-11-28 against Claude Code 2.1.330, using a test server that put different markers in each:

| The tool returned | The model received |
|---|---|
| Text only | The text |
| Text and `structuredContent` | Only `structuredContent`, serialized to JSON |
| `structuredContent` only | `structuredContent`, serialized to JSON |
| Both, with an `outputSchema` declared | Only `structuredContent` |
| Both, with `isError: true` | Only the text |

Claude Desktop behaves the same way according to the report in brianmd/mailmate#2. Other clients may show only the text. A server that puts different information in the two copies is therefore wrong for some client, whichever way it splits them.

That is what happened from 2.1.0 to 2.2.2. A CSV `search` also sent `structuredContent: {stats: …}`, so Claude Code and Claude Desktop showed the match count and none of the rows, and lost the query-translation notice too.

**Why not choose by client?** Each client names itself in `initialize` (`clientInfo`), but its behavior changes between versions without notice, and the protocol leaves the choice to the client. A table of client quirks would quietly go stale. Making both copies complete works for every client.

**Why not a flag for "structured or text"?** The model making the call cannot choose which copy its client shows, so such a flag would really select an envelope the client may ignore. The thing the caller does choose is the format of the data, and the rule above derives the envelope from it.

## How it is tested

- `test/test_mcp_protocol.rb` starts the real `exe/mailmate-mcp` against a throwaway mail store, speaks JSON-RPC to it, and checks the result of every read-side tool except `verify` against the rule. Run against 2.2.2 it fails on the CSV search.
- `test/test_mcp_contract.rb` checks, for every tool and every input property, that the property changes what reaches the CLI, that the CLI's own parser accepts the arguments built (including a value that starts with a dash), and that arguments the schema does not allow are rejected. `send` and `draft` pass most flags through to MailMate's `emate`, so for those two the check is our own flag parsing plus a list of the `emate` flags the tools may use. Because every tool runs its CLI in-process, the CLI tests then cover the behavior behind each tool.
- `test/test_mcp.rb` holds the specific mappings, such as which `search` format sends `structuredContent`.

## Arguments are checked against the schema

Every call is checked against the tool's own `inputSchema` before anything runs (`argument_problems` in `lib/mailmate/mcp.rb`). An unknown argument, a missing required one, a value of the wrong type, or a value outside an `enum` is rejected with a result marked `isError` that lists every problem, suggests the nearest valid name for a misspelling, and lists the valid arguments. It is a tool error and not a protocol error, so the model sees the message and can correct the call, as 2025-11-25 asks.

Before 2.3.0 the handlers read the keys they knew and ignored the rest. A misspelled `limt: 5` ran an unlimited search, `headers_only: "false"` turned the flag on because a non-empty string is truthy, and `limit: "ten"` became `--limit 0`, each without a word.

Two leniencies are deliberate, and both are lossless. `null` means "not given", for every argument. An integer is accepted where a string is expected, because ids are typed as strings and often arrive as integers.

## Values are never read as options

Each tool turns its arguments into a command line for the matching CLI, and two rules keep a value from being mistaken for an option.

**Queries, ids and action words follow a `--`.** That marker ends option parsing, so a value that starts with a dash stays a value. Before 2.3.0 the documented negation `-is:unread` failed as an invalid option, a query of `-a` silently became `--all`, and a Message-ID that starts with a dash could not be read. A search given `fields` but no `query` also sent an empty query, which searched all mail, where the default is today's.

**`send` and `draft` refuse option-shaped values.** Their arguments end up on the command line of MailMate's `emate`, which reads any option-shaped token as an option wherever it sits. A `from`, `to`, `cc`, `bcc` or `subject` that starts with a dash followed by a letter is refused, an attachment must be an absolute path, and only one of `reply_to`, `reply_all_to` and `forward` may be given. Before 2.3.0 an attachment of `--send-now=true` passed straight through, and `mm-draft` refused only the exact token `--send-now`. `mm-draft` now refuses both spellings, on every token. Whether `emate` honors the `=true` spelling was not tested, since the test would send mail.

## Results are always valid UTF-8

A JSON string must be valid UTF-8, and mail is not always. `message` with `raw: true` returns the file's bytes, and some messages carry stray Latin-1 bytes. Tool output is converted before it is sent: valid UTF-8 passes through unchanged and any other byte becomes U+FFFD, the replacement character. Before 2.3.0 such a result could not be serialized. For exact bytes, read the file at the `path` that `resolve_id` returns.

## Protocol versions

`initialize` echoes the client's requested version when the server supports it. That is the 2025-11-25 lifecycle rule. The supported list is `SUPPORTED_PROTOCOL_VERSIONS` in `lib/mailmate/mcp.rb`: 2025-11-25, 2025-06-18 and 2024-11-05. The server behaves the same under all three. The newer fields it sends, `structuredContent` and tool `title` from 2025-06-18 and tool annotations from 2025-03-26, are extra fields that an older client ignores. Before 2.3.0 the server answered 2024-11-05 to every client while already sending those fields.

For any other request the server offers the newest version it supports that is not newer than the request, and its newest of all when there is none. 2025-03-26 is left off the list on purpose: it is the one revision that obliges a server to accept JSON-RPC batches, which this server rejects. A client asking for it is offered 2024-11-05, which a client of that age also speaks.

Two 2025-11-25 rules apply directly. An unknown tool is a JSON-RPC error (`-32602`), while a tool that ran and failed is a result with `isError`. And JSON-RPC batches, which exist only in 2025-03-26, get an `Invalid Request` error (`-32600`). Before 2.3.0 a batch, or any line that was not a JSON object, crashed the server. A message without an `id` is a notification, so it is never answered and never runs a tool.

The 2026-07-28 revision is not supported. It drops the `initialize` handshake: each request carries its own version, servers must implement `server/discover`, and every result carries `resultType`. Clients still open with `initialize` (Claude Code 2.1.330 requests 2025-11-25), and that revision allows a server to support both styles, so adding it can wait until clients start using it.
