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

- `test/test_mcp_protocol.rb` starts the real `exe/mailmate-mcp` against a throwaway mail store, speaks JSON-RPC to it, and checks every read-side tool's result against the rule. Run against 2.2.2 it fails on the CSV search.
- `test/test_mcp_contract.rb` checks, for every tool and every input property, that the property changes what reaches the CLI and that the CLI's own parser accepts the arguments built. Because every tool runs its CLI in-process, the CLI tests then cover the behavior behind each tool.
- `test/test_mcp.rb` holds the specific mappings, such as which `search` format sends `structuredContent`.

## Known gap

The server announces protocol version `2024-11-05`, but `structuredContent` and tool `title` fields first appeared in `2025-06-18`. Clients accept them anyway. Moving the announced version forward is a separate change.
