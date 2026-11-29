# frozen_string_literal: true

require "optparse"
require "json"
require "mailmate/eml_lookup"
require "mailmate/header_reader"
require "mailmate/mid_url"
# `mail` is required lazily inside run() — the --raw and --mailmate paths
# never parse the message, so they shouldn't pay ~50 ms loading the gem.

module Mailmate
  module CLI
    # `mmmessage` — print a decoded MailMate message by its eml-id.
    # Ports the standalone mailmate-message script. Headers + plain-text body
    # by default; `--raw` for the original .eml bytes; `--text-only` for just
    # the body.
    # @api private
    module Message
      extend self

      def run(argv)
        opts = parse_options(argv)
        input = argv.first

        return usage_error("missing <id>") if input.nil? || input.empty?

        # Accept either eml-id (all digits) or RFC Message-ID (with or without
        # angle brackets). Lets you copy/paste from any machine without caring
        # whether the local eml-id matches.
        eml_id = Mailmate::EmlLookup.resolve_id(input)
        if eml_id.nil? || eml_id.zero?
          warn "Not found: #{input.inspect} (couldn't resolve as eml-id or Message-ID)"
          return 1
        end

        path = Mailmate::EmlLookup.path_for(eml_id)
        unless path
          warn "Not found: #{eml_id}.eml"
          return 1
        end

        return print_identifiers(eml_id, path) if opts[:resolve]

        if opts[:mailmate]
          require_relative "open"
          # Hand off to mmopen — same id resolution already done, but Open re-resolves
          # so the two paths stay symmetric. Tiny double-resolve is fine.
          return Mailmate::CLI::Open.run([input])
        end

        if opts[:raw]
          $stdout.binmode
          $stdout.write(File.binread(path))
          return 0
        end

        require "mail"
        mail = Mail.read(path)
        print_headers(mail, eml_id, path) unless opts[:text_only]
        $stdout.puts text_body(mail, markdown: opts[:markdown])
        0
      end

      def parse_options(argv)
        opts = { raw: false, text_only: false, mailmate: false, markdown: false, resolve: false }
        OptionParser.new do |o|
          o.banner = "Usage: mmmessage <id> [--raw|--text-only|--mailmate|--markdown|--resolve]"
          o.separator ""
          o.separator "<id> can be a local eml-id (e.g. 183715), an RFC Message-ID"
          o.separator "(with or without angle brackets, e.g. <abc@example.com>), or"
          o.separator "a message://%3C...%3E URL. The latter two are portable across"
          o.separator "machines and survive copy/paste between desktop/laptop/iPad."
          o.on("--raw", "Output raw .eml bytes") { opts[:raw] = true }
          o.on("--text-only", "Output decoded body only (no headers block)") { opts[:text_only] = true }
          o.on("--mailmate", "Open in MailMate's UI instead of printing (alias for `mmopen <id>`)") { opts[:mailmate] = true }
          o.on("--markdown", "Render HTML body as clean markdown (no-op for plain-text messages)") { opts[:markdown] = true }
          o.on("--resolve", "Print the message's identifiers as JSON instead: eml_id, message_id, message_url (portable), mid_url (drives MailMate locally), path, mailbox") { opts[:resolve] = true }
        end.parse!(argv)
        opts
      end

      # `--resolve`: every identifier for one message, as one JSON object.
      # The MCP `resolve_id` tool is this, verbatim.
      def print_identifiers(eml_id, path)
        message_id = Mailmate::HeaderReader.message_id(path)
        $stdout.puts JSON.pretty_generate(
          eml_id:      eml_id,
          message_id:  message_id,
          message_url: message_id ? Mailmate::MidUrl.message_url_for(message_id) : nil,
          mid_url:     message_id ? Mailmate::MidUrl.for(message_id) : nil,
          path:        path,
          mailbox:     Mailmate::EmlLookup.mailbox_for(path),
        )
        0
      end

      def usage_error(msg)
        warn "mmmessage: #{msg}"
        warn "Usage: mmmessage <id> [--raw|--text-only|--mailmate|--markdown|--resolve]"
        warn "  <id> is either an eml-id (digits) or an RFC Message-ID."
        2
      end

      def print_headers(mail, eml_id, path)
        $stdout.puts "eml-id:     #{eml_id}"
        $stdout.puts "path:       #{path}"
        $stdout.puts "mailbox:    #{Mailmate::EmlLookup.mailbox_for(path)}"
        $stdout.puts "from:       #{Array(mail.from).join(", ")}" if mail.from
        $stdout.puts "to:         #{Array(mail.to).join(", ")}"   if mail.to
        $stdout.puts "cc:         #{Array(mail.cc).join(", ")}"   if mail.cc
        $stdout.puts "subject:    #{mail.subject}"
        $stdout.puts "date:       #{Mailmate.localize(mail.date)&.iso8601}"
        $stdout.puts "message-id: #{mail.message_id}"
        thread_id = Mailmate::Attributes.thread_id_for(mail)
        $stdout.puts "thread-id:  #{thread_id}" if thread_id
        tags = user_tags(eml_id)
        $stdout.puts "tags:       #{tags.join(", ")}" unless tags.empty?
        if mail.attachments.any?
          $stdout.puts "attachments:"
          mail.attachments.each do |a|
            sz = begin
              a.body.decoded.bytesize
            rescue StandardError
              0
            end
            $stdout.puts "  - #{a.filename || "(no name)"}  #{a.mime_type}  #{sz}b"
          end
        end
        $stdout.puts
      end

      # User tags applied to this message, from MailMate's `#flags` index —
      # tags live there as IMAP keywords, not in the .eml, so the parsed Mail
      # can't see them. Drops `\…` (RFC) and `$…` (Apple/Thunderbird) system
      # flags so only user-facing tags show. Same derivation as mmsearch's
      # `tags` column. Returns [] when the index is missing or the message
      # has none.
      def user_tags(eml_id)
        return [] if eml_id.nil?
        flags = (Mailmate::IndexReader.for("#flags").flags_for(eml_id.to_i) rescue [])
        flags.reject { |f| f.start_with?("\\", "$") }
      end

      def text_body(mail, markdown: false)
        if mail.text_part
          # text/plain is already plain — markdown flag is a no-op here.
          mail.text_part.decoded.force_encoding("UTF-8").scrub
        elsif mail.html_part
          html = mail.html_part.decoded.force_encoding("UTF-8").scrub
          markdown ? html_to_markdown(html) : "[no text/plain part — HTML rendered below; use --raw for original]\n\n#{html}"
        else
          body = mail.body.decoded.to_s.force_encoding("UTF-8").scrub
          if markdown && html_like?(mail, body)
            html_to_markdown(body)
          else
            body
          end
        end
      end

      # Heuristic for "this body is HTML even though Mail couldn't structure it"
      # — covers single-part text/html messages where mail.html_part is nil and
      # we'd otherwise dump the raw markup.
      def html_like?(mail, body)
        ct = mail.content_type.to_s.downcase
        ct.include?("text/html") || body =~ /\A\s*<(?:!doctype html|html|body|head)\b/i
      end

      # HTML → clean markdown for terminal reading, via the shared converter
      # (Mailmate::HtmlMarkdown — ReplyPrefill quotes HTML-only parents with
      # the same passes). Degrades to the raw HTML with a hint rather than
      # `exit`: a library method must not kill its host, and the in-process
      # MCP server would otherwise die on the SystemExit (its dispatch rescues
      # StandardError only).
      def html_to_markdown(html)
        require_relative "../html_markdown"
        md = Mailmate::HtmlMarkdown.convert(html)
        return md if md

        warn "mmmessage --markdown needs the reverse_markdown gem (which pulls nokogiri)."
        warn "Install it with:  gem install reverse_markdown"
        warn "Falling back to raw HTML."
        html
      end
    end
  end
end
