require "json"
# frozen_string_literal: true

require_relative "test_helper"
require "mailmate/cli/search"
require "mail"
require "tmpdir"
require "fileutils"

# Tests for Mailmate::CLI::Search helpers. Each helper is a module method
# reachable directly (the module `extend self`s), so we can test them as
# pure functions against constructed Mail objects and tmpdir IMAP trees.
class TestCliSearch < Minitest::Test
  include Mailmate::TestHelpers

  S = Mailmate::CLI::Search

  # ---- tokenize ----

  def test_tokenize_splits_on_whitespace
    assert_equal %w[a b c], S.tokenize("a b c")
  end

  def test_tokenize_preserves_quoted_phrases
    assert_equal ["a", "b c d", "e"], S.tokenize('a "b c d" e')
  end

  def test_tokenize_handles_unterminated_quote
    # Unterminated quote consumes to end-of-string.
    assert_equal ["x", "rest of line"], S.tokenize('x "rest of line')
  end

  def test_tokenize_empty
    assert_equal [], S.tokenize("")
  end

  def test_tokenize_collapses_extra_whitespace
    assert_equal %w[a b], S.tokenize("a   b")
  end

  # ---- parse_search ----
  #
  # parse_search returns an array of or-groups, each an array of specs.
  # A single-group query is [[spec, ...]].

  def test_parse_search_bare_term_routes_to_message_or_body
    # Post-fix default: bare tokens match MailMate UI's "Common" specifier
    # (headers OR body). See cli/search.rb parse_search.
    specs = S.parse_search("hello")
    assert_equal [[[:message_or_body, "hello", false]]], specs
  end

  def test_parse_search_with_modifier
    specs = S.parse_search("f freron")
    assert_equal [[[:from, "freron", false]]], specs
  end

  def test_parse_search_subject_modifier
    specs = S.parse_search("s digest")
    assert_equal [[[:subject, "digest", false]]], specs
  end

  def test_parse_search_negation_with_modifier
    specs = S.parse_search("f !smith")
    assert_equal [[[:from, "smith", true]]], specs
  end

  def test_parse_search_negation_on_bare_term
    specs = S.parse_search("!spam")
    assert_equal [[[:message_or_body, "spam", true]]], specs
  end

  def test_parse_search_multiple_specs
    specs = S.parse_search("f alice s urgent")
    assert_equal [[[:from, "alice", false], [:subject, "urgent", false]]], specs
  end

  def test_parse_search_modifier_at_end_falls_through
    # A modifier with no following operand becomes a bare term.
    specs = S.parse_search("f")
    assert_equal [[[:message_or_body, "f", false]]], specs
  end

  def test_parse_search_lowercases_terms
    specs = S.parse_search("URGENT")
    assert_equal "urgent", specs.first.first[1]
  end

  # ---- parse_search: or-groups ----

  def test_parse_search_or_splits_groups_and_binds_looser_than_and
    specs = S.parse_search("f bob s invoice or f ann s invoice")
    assert_equal [
      [[:from, "bob", false], [:subject, "invoice", false]],
      [[:from, "ann", false], [:subject, "invoice", false]],
    ], specs
  end

  def test_parse_search_or_group_opening_bare_term_inherits_modifier
    # The app's `d 2024 or 2025 or 2y` shorthand: the modifier in force
    # carries across `or` when the next group opens with a bare term.
    specs = S.parse_search("d 2024 or 2025 or 2y")
    assert_equal [
      [[:date, "2024", false]],
      [[:date, "2025", false]],
      [[:date, "2y", false]],
    ], specs
  end

  def test_parse_search_or_inheritance_uses_last_modifier_in_force
    specs = S.parse_search("f bob d 1h or 2026-08-09")
    assert_equal [
      [[:from, "bob", false], [:date, "1h", false]],
      [[:date, "2026-08-09", false]],
    ], specs
  end

  def test_parse_search_or_only_first_bare_term_inherits
    specs = S.parse_search("d 2024 or 2025 invoice")
    assert_equal [
      [[:date, "2024", false]],
      [[:date, "2025", false], [:message_or_body, "invoice", false]],
    ], specs
  end

  def test_parse_search_quoted_or_is_a_literal_term
    assert_equal [[[:subject, "or", false]]], S.parse_search('s "or"')
    assert_equal [[[:message_or_body, "or", false]]], S.parse_search('"or"')
  end

  def test_parse_search_quoted_group_opener_does_not_inherit
    specs = S.parse_search('d 2024 or "2025"')
    assert_equal [
      [[:date, "2024", false]],
      [[:message_or_body, "2025", false]],
    ], specs
  end

  def test_parse_search_dangling_or_drops_empty_group
    assert_equal [[[:from, "bob", false]]], S.parse_search("f bob or")
    assert_equal [[[:from, "bob", false]]], S.parse_search("or f bob")
    assert_equal [], S.parse_search("or")
  end

  def test_matches_any_or_group_suffices
    mail = make_mail(date: Time.utc(2025, 6, 15, 12))
    hit  = S.order_specs(S.parse_search("f a@b.com or f nobody"))
    miss = S.order_specs(S.parse_search("f nobody or f also-nobody"))
    assert S.matches?(mail, nil, hit, true)
    refute S.matches?(mail, nil, miss, true)
  end

  # ---- state specs (is:/has:) ----

  def test_parse_search_state_specs_are_native
    assert_equal [[[:state, "is:unread", false]]], S.parse_search("is:unread")
    assert_equal [[[:state, "is:unread", true]]],  S.parse_search("!is:unread")
    assert_equal [[[:state, "is:unread", true]]],  S.parse_search("-is:unread")
    assert_equal [[[:state, "has:attachment", false]]], S.parse_search("has:attachment")
    # Quoted stays a literal Common-specifier term.
    assert_equal [[[:message_or_body, "is:unread", false]]], S.parse_search('"is:unread"')
  end

  FLAG_MAP = {
    1 => [],                        # unread, unflagged
    2 => ["\\Seen"],                # read
    3 => ["\\Seen", "\\Flagged"],   # read + flagged
    4 => ["\\Seen", "\\Answered"],  # replied
  }.freeze
  CT_MAP = {
    1 => "multipart/mixed; boundary=x",
    2 => "multipart/alternative; boundary=y",
  }.freeze

  FakeFlagsReader = Struct.new(:x) do
    def flags_for(id) = FLAG_MAP.fetch(id, [])
  end
  FakeCtReader = Struct.new(:x) do
    def value_for(id) = CT_MAP[id]
  end

  def with_state_readers(&blk)
    readers = { "#flags" => FakeFlagsReader.new, "content-type" => FakeCtReader.new }
    S.stub(:reader_for, ->(name) { readers[name] }, &blk)
  end

  def test_state_specs_match_flags_and_attachment_layout
    with_state_readers do
      unread = S.parse_search("is:unread")
      assert S.matches?(nil, "1", unread, true)
      refute S.matches?(nil, "2", unread, true)
      assert S.matches?(nil, "2", S.parse_search("is:read"), true)
      assert S.matches?(nil, "3", S.parse_search("is:flagged"), true)
      assert S.matches?(nil, "3", S.parse_search("is:starred"), true) # gmail synonym
      refute S.matches?(nil, "2", S.parse_search("is:flagged"), true)
      assert S.matches?(nil, "4", S.parse_search("is:replied"), true)
      assert S.matches?(nil, "1", S.parse_search("has:attachment"), true)
      refute S.matches?(nil, "2", S.parse_search("has:attachment"), true)
      # Negation, both spellings.
      refute S.matches?(nil, "1", S.parse_search("!is:unread"), true)
      assert S.matches?(nil, "2", S.parse_search("-is:unread"), true)
    end
  end

  def test_date_spec_error_flags_unknown_state_values
    err = S.date_spec_error(S.parse_search("is:snoozed").first)
    assert_includes err, "is:snoozed"
    assert_includes err, "is:unread"
    assert_nil S.date_spec_error(S.parse_search("is:unread has:attachment d 7d").first)
  end

  def test_is_archived_reads_the_path
    with_state_readers do
      groups = S.parse_search("is:archived")
      assert S.matches?(nil, "1", groups, true, "/imap/x/Archive.mailbox/Messages/1.eml")
      refute S.matches?(nil, "1", groups, true, "/imap/x/INBOX.mailbox/Messages/1.eml")
      refute S.matches?(nil, "1", S.parse_search("-is:archived"), true, "/imap/x/Archive.mailbox/Messages/1.eml")
    end
  end

  # ---- arbitrary header specs ----

  def test_parse_search_header_specs_are_native
    assert_equal [[[:header, "delivered-to:joe", false]]], S.parse_search("delivered-to:joe")
    assert_equal [[[:header, "delivered-to:joe", true]]],  S.parse_search("!delivered-to:joe")
    assert_equal [[[:header, "x-mailer.name:mailmate", false]]], S.parse_search("x-mailer.name:mailmate")
    # Foreign keys stay literal (the translator/hint pipeline owns them),
    # URL-shaped tokens stay literal, quoted tokens stay literal.
    assert_equal [[[:message_or_body, "after:8am", false]]], S.parse_search("after:8am")
    assert_equal [[[:message_or_body, "date-received:8am", false]]], S.parse_search("date-received:8am")
    assert_equal [[[:message_or_body, "http://example.com", false]]], S.parse_search("http://example.com")
    assert_equal [[[:message_or_body, "delivered-to:joe", false]]], S.parse_search('"delivered-to:joe"')
  end

  HEADER_MAP = { 10 => "joe@example.com", 11 => "ann@example.com" }.freeze
  FakeHeaderReader = Struct.new(:x) do
    def value_for(id) = HEADER_MAP[id]
  end

  def test_header_specs_match_via_index
    readers = { "delivered-to" => FakeHeaderReader.new }
    S.stub(:reader_for, ->(name) { readers[name] }) do
      groups = S.parse_search("delivered-to:joe")
      assert S.matches?(nil, "10", groups, true)
      refute S.matches?(nil, "11", groups, true)
      # Subpath is ignored: the whole header value is the haystack.
      assert S.matches?(nil, "10", S.parse_search("delivered-to.name:joe"), true)
    end
  end

  def test_date_spec_error_flags_unindexed_headers
    S.stub(:reader_for, ->(_name) { nil }) do
      err = S.date_spec_error(S.parse_search("x-no-such-header:foo").first)
      assert_includes err, "x-no-such-header"
      assert_includes err, "literal"
    end
    S.stub(:reader_for, ->(_name) { FakeHeaderReader.new }) do
      assert_nil S.date_spec_error(S.parse_search("delivered-to:joe").first)
    end
  end

  # ---- date_matches? ----

  def make_mail(date:)
    Mail.new do
      from "a@b.com"; to "c@d.com"; subject "x"; date date.rfc2822
    end
  end

  # Absolute-date fixtures use noon UTC: matching converts to the display
  # zone (same as the date/time output columns), and noon lands on the same
  # calendar day in any test-runner zone within ±11 hours of UTC — midnight
  # would shift a day west of Greenwich.
  def test_date_matches_year_only
    mail = make_mail(date: Time.utc(2025, 6, 15, 12))
    assert S.date_matches?(mail, nil, "2025")
    refute S.date_matches?(mail, nil, "2024")
  end

  def test_date_matches_year_month
    mail = make_mail(date: Time.utc(2025, 6, 15, 12))
    assert S.date_matches?(mail, nil, "2025-06")
    refute S.date_matches?(mail, nil, "2025-07")
  end

  def test_date_matches_full_date
    mail = make_mail(date: Time.utc(2025, 6, 15, 12))
    assert S.date_matches?(mail, nil, "2025-06-15")
    refute S.date_matches?(mail, nil, "2025-06-16")
  end

  def test_date_matches_slash_dates_month_first_by_default
    mail = make_mail(date: Time.utc(2025, 6, 15, 12))
    assert S.date_matches?(mail, nil, "6/15/2025")
    assert S.date_matches?(mail, nil, "6/2025")
    refute S.date_matches?(mail, nil, "7/15/2025")
    # 15/6/2025 is month 15 under M/D/Y — an invalid date, not a match.
    refute S.date_matches?(mail, nil, "15/6/2025")
  end

  def test_date_matches_slash_dates_day_first_when_european
    S.date_order = :dmy
    mail = make_mail(date: Time.utc(2025, 6, 15, 12))
    assert S.date_matches?(mail, nil, "15/6/2025")
    refute S.date_matches?(mail, nil, "15/7/2025")
  ensure
    S.date_order = :mdy
  end

  def test_date_order_flip_resets_the_range_memo
    mail = make_mail(date: Time.utc(2025, 3, 5, 12))
    S.date_order = :mdy
    assert S.date_matches?(mail, nil, "3/5/2025")  # March 5 (memoized)
    S.date_order = :dmy
    refute S.date_matches?(mail, nil, "3/5/2025")  # now May 3
  ensure
    S.date_order = :mdy
  end

  def test_date_spec_error_flags_impossible_calendar_dates
    ["d 2026-02-31", "d 2026-13", "d 2026-13-05"].each do |q|
      err = S.date_spec_error(S.parse_search(q).first)
      refute_nil err, "expected #{q.inspect} to error"
      assert_includes err, "cannot match"
    end
  end

  def test_date_spec_error_hints_at_day_first_ordering
    err = S.date_spec_error(S.parse_search("d 13/8/2026").first)
    assert_includes err, "--european"
  end

  def test_date_matches_day_in_display_zone_not_senders
    # 2am UTC is the previous evening anywhere west of UTC. Whatever day
    # localize says a message displays under is the day a search must find
    # it under — sender-local and display day differ for this instant in
    # most zones, and the display day wins.
    t = Time.utc(2025, 6, 15, 2)
    display_day = Mailmate.localize(t).strftime("%Y-%m-%d")
    assert S.date_matches?(make_mail(date: t), nil, display_day)
  end

  def test_date_matches_relative_days
    # `1d` = today only; `2d` = yesterday and today; `10d` reaches back 9.
    assert S.date_matches?(make_mail(date: Time.now), nil, "1d")
    five_days = make_mail(date: Time.now - 5 * 86_400)
    assert S.date_matches?(five_days, nil, "10d")
    refute S.date_matches?(five_days, nil, "5d")
    assert S.date_matches?(five_days, nil, "6d")
    refute S.date_matches?(five_days, nil, "1d")
  end

  def test_date_matches_hour_window_is_rolling
    assert S.date_matches?(make_mail(date: Time.now - 1800), nil, "1h")
    two_hours = make_mail(date: Time.now - 2 * 3600)
    refute S.date_matches?(two_hours, nil, "1h")
    assert S.date_matches?(two_hours, nil, "24h")
    assert S.date_matches?(two_hours, nil, "<1h") # older than the 1h window
  end

  # Calendar units floor to the unit start (app parity: "1y means this year
  # and not 365 days"). Ranges are tested through compile_period_range with
  # a fixed `today` so the assertions don't drift with the clock.
  def test_relative_units_floor_to_unit_start
    today = Date.new(2026, 8, 18) # a Tuesday
    assert_equal [20260818, 9999_12_31], S.compile_period_range("1d", today)
    assert_equal [20260817, 9999_12_31], S.compile_period_range("1w", today)  # Monday this week
    assert_equal [20260810, 9999_12_31], S.compile_period_range("2w", today)
    assert_equal [20260801, 9999_12_31], S.compile_period_range("1m", today)
    assert_equal [20260701, 9999_12_31], S.compile_period_range("2m", today)
    assert_equal [20260101, 9999_12_31], S.compile_period_range("1y", today)
    assert_equal [20250101, 9999_12_31], S.compile_period_range("2y", today)
  end

  def test_date_matches_relative_weeks_months_years
    # This-year mail matches 1y; last-year mail needs 2y.
    jan1 = Date.new(Date.today.year, 1, 1).to_time + 12 * 3600
    mail = make_mail(date: jan1)
    assert S.date_matches?(mail, nil, "1y")
    prev = make_mail(date: jan1 - 2 * 86_400) # Dec 30 last year
    refute S.date_matches?(prev, nil, "1y")
    assert S.date_matches?(prev, nil, "2y")
  end

  def test_day_of_month_terms_pick_most_recent_occurrence
    today = Date.new(2026, 8, 18)
    assert_equal [20260807, 20260807], S.compile_period_range("7", today)
    assert_equal [20260818, 20260818], S.compile_period_range("18", today)
    assert_equal [20260720, 20260720], S.compile_period_range("20", today)   # still ahead this month
    assert_equal [20260131, 20260131], S.compile_period_range("31", Date.new(2026, 3, 5)) # Feb has no 31st
    assert_nil S.compile_period_range("32", today)
    assert_nil S.compile_period_range("365", today)
  end

  def test_month_day_terms_pick_most_recent_occurrence
    today = Date.new(2026, 8, 18)
    assert_equal [20260704, 20260704], S.compile_period_range("7-4", today)   # M-D: July 4
    assert_equal [20251225, 20251225], S.compile_period_range("12-25", today) # last Christmas
    S.date_order = :dmy
    assert_equal [20260407, 20260407], S.compile_period_range("7-4", today)   # D-M: April 7
  ensure
    S.date_order = :mdy
  end

  def test_date_matches_invalid_term_returns_false
    mail = make_mail(date: Time.now)
    refute S.date_matches?(mail, nil, "not-a-date")
  end

  def test_date_matches_comparisons_on_month
    june = make_mail(date: Time.utc(2025, 6, 15, 12))
    assert S.date_matches?(june, nil, ">2025-05")
    refute S.date_matches?(june, nil, ">2025-06")   # > excludes the period
    assert S.date_matches?(june, nil, ">=2025-06")
    assert S.date_matches?(june, nil, "<2025-07")
    refute S.date_matches?(june, nil, "<2025-06")   # < excludes the period
    assert S.date_matches?(june, nil, "<=2025-06")
    refute S.date_matches?(june, nil, "<=2025-05")
  end

  def test_date_matches_comparisons_on_day_and_year
    mail = make_mail(date: Time.utc(2025, 6, 15, 12))
    assert S.date_matches?(mail, nil, ">2025-06-14")
    refute S.date_matches?(mail, nil, ">2025-06-15")
    assert S.date_matches?(mail, nil, "<2026")
    refute S.date_matches?(mail, nil, "<2025")
  end

  def test_date_matches_comparison_on_relative_window
    old = make_mail(date: Time.now - 5 * 86_400)
    # `<3d` = before the 3-day window opens — same set as `d !3d`.
    assert S.date_matches?(old, nil, "<3d")
    refute S.date_matches?(make_mail(date: Time.now), nil, "<3d")
  end

  # ---- date_spec_error ----

  def test_date_spec_error_flags_empty_intersection
    specs = S.parse_search("d >2026 d <2025").first
    err = S.date_spec_error(specs)
    assert_includes err, "impossible date range"
    assert_includes err, "d >2026"
    assert_includes err, "d <2025"
  end

  def test_date_spec_error_flags_a_term_that_cannot_match
    # Nothing is after a window that already extends to the future, and a
    # zero-length window contains nothing.
    ["d >3d", "d >1h", "d 0d", "d 0h"].each do |q|
      err = S.date_spec_error(S.parse_search(q).first)
      refute_nil err, "expected #{q.inspect} to error"
      assert_includes err, "cannot match"
    end
  end

  def test_date_spec_error_accepts_valid_combinations
    assert_nil S.date_spec_error(S.parse_search("d >=2026-05 d <2026-08").first)
    assert_nil S.date_spec_error(S.parse_search("d 2026 d 2026-05").first)
    assert_nil S.date_spec_error(S.parse_search("f bob s invoice").first)
    assert_nil S.date_spec_error(S.parse_search("d 24h").first)
    # Negated windows subtract, not intersect — never "impossible".
    assert_nil S.date_spec_error(S.parse_search("d 2y d !3d").first)
    # Day and hour windows are different scales; no cross-family check.
    assert_nil S.date_spec_error(S.parse_search("d 24h d 2026").first)
  end

  # ---- exclude_quoted threading ----

  def test_body_value_threads_exclude_quoted_through_to_body_index_records
    seen = []
    stub_records = lambda do |eml_id, exclude_quoted: false|
      seen << exclude_quoted
      exclude_quoted ? ["unquoted only"] : ["unquoted text", "quoted text"]
    end
    S.stub(:body_index_records, stub_records) do
      v_default  = S.body_value("42", nil, nil)
      v_excluded = S.body_value("42", nil, nil, exclude_quoted: true)

      assert_includes v_default,  "quoted text"
      refute_includes v_excluded, "quoted text"
      assert_equal [false, true], seen
    end
  end

  def test_matches_body_threads_exclude_quoted_through_to_body_matching
    seen = []
    stub_records = lambda do |_eml_id, exclude_quoted: false|
      seen << exclude_quoted
      exclude_quoted ? ["clean body"] : ["clean body", "forwarded: junk"]
    end
    # body_candidates → nil forces the per-message body_index_records path
    # (the no-body-indexes fallback) so the stub below is authoritative.
    S.stub(:body_candidates, nil) do
      S.stub(:body_index_records, stub_records) do
        assert S.matches?(nil, "42", [[[:body, "junk", false]]], false, "/nope", index_only: true)
        refute S.matches?(nil, "42", [[[:body, "junk", false]]], false, "/nope", index_only: true, exclude_quoted: true)
      end
    end
    assert_equal [false, true], seen
  end

  # ---- body_value (index-first body matching) ----

  def test_body_value_prefers_unquoted_and_quoted_indexes
    # When MailMate has body-indexed the message, body_value uses
    # #unquoted#lc + #quoted#lc records — no .eml read needed. body_value
    # joins all returned segments with " ".
    S.stub(:body_index_records, ["hello there world", "previously: hi"]) do
      v = S.body_value("42", nil, nil)
      assert_includes v, "hello there world"
      assert_includes v, "previously: hi"
    end
  end

  def test_body_value_falls_back_to_mail_when_no_index_record
    # Index has no records — fall back to text_body(mail).
    S.stub(:body_index_records, []) do
      mail = Mail.new { from "a@b"; to "c@d"; subject "s"; date Time.now.rfc2822; body "Hello FROM Mail." }
      assert_includes S.body_value("42", mail, nil), "hello from mail."
    end
  end

  def test_body_value_lazily_reads_eml_when_no_index_no_mail
    # The miss-with-no-mail case: lazily Mail.read the .eml. Construct a real
    # .eml on disk so the load actually returns content.
    Dir.mktmpdir do |dir|
      eml = File.join(dir, "1.eml")
      File.write(eml, "From: a@b\nTo: c@d\nSubject: s\nDate: #{Time.now.rfc2822}\n\nLAZY BODY CONTENT")
      S.stub(:body_index_records, []) do
        assert_includes S.body_value("42", nil, eml), "lazy body content"
      end
    end
  end

  def test_body_value_returns_empty_when_no_index_no_mail_no_path
    S.stub(:body_index_records, []) do
      assert_equal "", S.body_value("42", nil, nil)
    end
  end

  # ---- matches? :body (per-message fallback path) ----

  def test_matches_body_uses_index_when_present
    # Specifically exercises the index-tier matches?(nil, eml_id, …, path) path
    # so we know body filters work with no preloaded mail.
    S.stub(:body_candidates, nil) do
      S.stub(:body_index_records, ["needle in haystack"]) do
        assert S.matches?(nil, "42", [[[:body, "needle", false]]], false, "/nope.eml")
        refute S.matches?(nil, "42", [[[:body, "missing", false]]], false, "/nope.eml")
      end
    end
  end

  def test_matches_body_respects_headers_only_short_circuit
    # headers_only=true means body matchers always fail without touching the index/mail.
    refute S.matches?(nil, "42", [[[:body, "anything", false]]], true, "/nope.eml")
  end

  # ---- --index-only short-circuits the fallback ----

  def test_body_value_index_only_skips_mail_fallback
    # Index has nothing; with index_only:true the helper must NOT fall back to
    # the parsed mail (which would otherwise have provided a match).
    S.stub(:body_index_records, []) do
      mail = Mail.new { from "a@b"; to "c@d"; subject "s"; date Time.now.rfc2822; body "matchable body content" }
      assert_equal "", S.body_value("42", mail, nil, index_only: true)
      # Sanity: same call without index_only DOES fall back and find the content.
      assert_includes S.body_value("42", mail, nil), "matchable body content"
    end
  end

  def test_body_value_index_only_skips_lazy_eml_read
    # Even with a real path to an .eml on disk, index_only must not crack it open.
    Dir.mktmpdir do |dir|
      eml = File.join(dir, "1.eml")
      File.write(eml, "From: a@b\nTo: c@d\nSubject: s\nDate: #{Time.now.rfc2822}\n\nBODY ON DISK")
      S.stub(:body_index_records, []) do
        assert_equal "", S.body_value("42", nil, eml, index_only: true)
        # Sanity: without index_only, the lazy Mail.read finds the body.
        assert_includes S.body_value("42", nil, eml), "body on disk"
      end
    end
  end

  def test_matches_body_with_index_only_finds_indexed_message
    S.stub(:body_candidates, nil) do
      S.stub(:body_index_records, ["found this in the index"]) do
        assert S.matches?(nil, "42", [[[:body, "found this", false]]], false, "/nope.eml", index_only: true)
      end
    end
  end

  def test_matches_body_with_index_only_misses_unindexed_message
    # No index record + index_only:true → no match, even though a real .eml
    # on disk would otherwise yield the content.
    Dir.mktmpdir do |dir|
      eml = File.join(dir, "1.eml")
      File.write(eml, "From: a@b\nSubject: s\nDate: #{Time.now.rfc2822}\n\nWOULD HAVE MATCHED")
      S.stub(:body_candidates, nil) do
        S.stub(:body_index_records, []) do
          refute S.matches?(nil, "42", [[[:body, "would have matched", false]]], false, eml, index_only: true)
          # Same query without index_only DOES find it via the lazy fallback.
          assert S.matches?(nil, "42", [[[:body, "would have matched", false]]], false, eml)
        end
      end
    end
  end

  # ---- matches? :body (inverted candidate path) ----

  def test_body_matches_uses_candidate_set_when_available
    cands = { 42 => true }
    S.stub(:body_candidates, cands) do
      assert S.body_matches?("42", nil, nil, "x", "x".b, index_only: true)
      refute S.body_matches?("99", nil, nil, "x", "x".b, index_only: true)
    end
  end

  def test_body_matches_indexed_non_candidate_is_definitive_miss
    # Body-indexed but not in the candidate set → real non-match; even the
    # --all mode (index_only: false) must NOT crack open the .eml.
    Dir.mktmpdir do |dir|
      eml = File.join(dir, "1.eml")
      File.write(eml, "From: a@b\nSubject: s\nDate: #{Time.now.rfc2822}\n\nWOULD HAVE MATCHED")
      S.stub(:body_candidates, {}) do
        S.stub(:body_indexed?, true) do
          refute S.body_matches?("42", nil, eml, "would have matched", "would have matched".b)
        end
      end
    end
  end

  def test_body_matches_unindexed_falls_back_to_eml_under_all
    # Not body-indexed at all → --all mode reads the .eml; index_only
    # (the default mode) still misses.
    Dir.mktmpdir do |dir|
      eml = File.join(dir, "1.eml")
      File.write(eml, "From: a@b\nSubject: s\nDate: #{Time.now.rfc2822}\n\nWOULD HAVE MATCHED")
      S.stub(:body_candidates, {}) do
        S.stub(:body_indexed?, false) do
          assert S.body_matches?("42", nil, eml, "would have matched", "would have matched".b)
          refute S.body_matches?("42", nil, eml, "would have matched", "would have matched".b, index_only: true)
        end
      end
    end
  end

  # ---- field_value ----

  # field_value(eml_id, mail, field) — index-first with mail fallback.
  # Passing eml_id=nil forces the mail-only path, which is what these
  # in-memory fixtures exercise.

  def test_field_value_from
    mail = Mail.new { from "Alice <alice@example.com>"; to "x@y"; subject "s"; date Time.now.rfc2822 }
    v = S.field_value(nil, mail, :from)
    assert_includes v, "alice@example.com"
  end

  def test_field_value_recipients_combines_to_and_cc
    mail = Mail.new { from "a@b"; to "to@x.com"; cc "cc@x.com"; subject "s"; date Time.now.rfc2822 }
    v = S.field_value(nil, mail, :recipients)
    assert_includes v, "to@x.com"
    assert_includes v, "cc@x.com"
  end

  def test_field_value_subject_downcased
    mail = Mail.new { from "a@b"; to "c@d"; subject "URGENT"; date Time.now.rfc2822 }
    assert_equal "urgent", S.field_value(nil, mail, :subject)
  end

  def test_field_value_address_any
    mail = Mail.new do
      from "a@b.com"; to "c@d.com"; subject "x"; date Time.now.rfc2822
    end
    v = S.field_value(nil, mail, :address_any)
    assert_includes v, "a@b.com"
    assert_includes v, "c@d.com"
  end

  def test_field_value_prefers_index_over_mail
    # When the index has a value, that's what we substring-match against —
    # the mail object is ignored. Lets us match without ever opening the .eml.
    S.stub(:header_index_value_lc, ->(_eml_id, name) { name == "subject" ? "from the index" : nil }) do
      mail = Mail.new { from "a@b"; to "c@d"; subject "from-the-mail"; date Time.now.rfc2822 }
      assert_equal "from the index", S.field_value("99", mail, :subject)
    end
  end

  # ---- outbound? ----

  def test_outbound_by_path_sent
    mail = Mail.new { from "a@b"; to "c@d"; subject "x"; date Time.now.rfc2822 }
    assert S.outbound?("/imap/acct1.imap/Sent Messages.mailbox/Messages/1.eml", mail)
  end

  def test_outbound_by_path_drafts
    mail = Mail.new { from "a@b"; to "c@d"; subject "x"; date Time.now.rfc2822 }
    assert S.outbound?("/imap/acct1.imap/Drafts.mailbox/Messages/1.eml", mail)
  end

  def test_outbound_by_identity_when_path_neutral
    with_config(env: { "MAILMATE_IDENTITIES" => "me@example.com" }) do
      mail = Mail.new { from "me@example.com"; to "x@y"; subject "x"; date Time.now.rfc2822 }
      assert S.outbound?("/imap/acct1.imap/INBOX.mailbox/Messages/1.eml", mail)
    end
  end

  def test_outbound_false_when_neither
    with_config(env: { "MAILMATE_IDENTITIES" => "me@example.com" }) do
      mail = Mail.new { from "other@example.com"; to "x@y"; subject "x"; date Time.now.rfc2822 }
      refute S.outbound?("/imap/acct1.imap/INBOX.mailbox/Messages/1.eml", mail)
    end
  end

  # ---- party_for ----

  # party_for now takes (eml_id, mail, outbound) — eml_id is used to read
  # to/cc/from from MailMate's per-header indexes before falling back to
  # the Mail object. nil eml_id forces the mail-only path, which is what
  # these in-memory fixtures exercise.

  def test_party_for_inbound_shows_from
    mail = Mail.new { from "alice@example.com"; to "me@example.com"; subject "x"; date Time.now.rfc2822 }
    assert_equal "alice@example.com", S.party_for(nil, mail, false)
  end

  def test_party_for_outbound_filters_my_addresses
    with_config(env: { "MAILMATE_IDENTITIES" => "me@example.com",
                       "MAILMATE_APP_SUPPORT_DIR" => "/nonexistent-mailmate-for-tests" }) do
      mail = Mail.new do
        from "me@example.com"
        to ["me@example.com", "client@example.com"]
        subject "x"; date Time.now.rfc2822
      end
      result = S.party_for(nil, mail, true)
      assert_includes result, "client@example.com"
      refute_includes result, "me@example.com"
    end
  end

  def test_party_for_outbound_falls_back_when_only_me
    with_config(env: { "MAILMATE_IDENTITIES" => "me@example.com",
                       "MAILMATE_APP_SUPPORT_DIR" => "/nonexistent-mailmate-for-tests" }) do
      mail = Mail.new do
        from "me@example.com"; to "me@example.com"; subject "x"; date Time.now.rfc2822
      end
      # Self-sent — fallback shows the raw to: even if it's me.
      result = S.party_for(nil, mail, true)
      assert_includes result, "me@example.com"
    end
  end

  # ---- extract ----

  def test_extract_id
    mail = Mail.new { from "a@b"; to "c@d"; subject "x"; date Time.now.rfc2822 }
    assert_equal "42", S.extract("id", "42", "/path", mail)
  end

  def test_extract_path
    mail = Mail.new { from "a@b"; to "c@d"; subject "x"; date Time.now.rfc2822 }
    assert_equal "/p/to/1.eml", S.extract("path", "1", "/p/to/1.eml", mail)
  end

  # Scope app_support_dir to a nonexistent path so the per-header indexes
  # aren't available — extract falls back to the mail object, which is what
  # these tests are actually exercising.
  def with_no_indexes(&block)
    with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => "/nonexistent-mailmate-for-tests" }, &block)
  end

  def test_extract_subject
    with_no_indexes do
      mail = Mail.new { from "a@b"; to "c@d"; subject "Hello"; date Time.now.rfc2822 }
      assert_equal "Hello", S.extract("subject", "1", "/p", mail)
    end
  end

  def test_extract_from
    with_no_indexes do
      mail = Mail.new { from "alice@example.com"; to "c@d"; subject "x"; date Time.now.rfc2822 }
      assert_equal "alice@example.com", S.extract("from", "1", "/p", mail)
    end
  end

  def test_extract_to
    with_no_indexes do
      mail = Mail.new { from "a@b"; to "bob@x.com"; subject "x"; date Time.now.rfc2822 }
      assert_equal "bob@x.com", S.extract("to", "1", "/p", mail)
    end
  end

  # ---- index-first behavior (new) ----

  def test_extract_prefers_index_value_over_mail
    fake_index = { "subject" => "From-Index", "from" => "Alice <alice@example.com>" }
    S.stub(:header_index_value, ->(_eml_id, name) { fake_index[name] }) do
      mail = Mail.new { from "ignored@example.com"; to "x@y"; subject "From-Mail"; date Time.now.rfc2822 }
      assert_equal "From-Index", S.extract("subject", "1", "/p", mail),
        "subject should come from the index when present"
      assert_equal "Alice <alice@example.com>", S.extract("from", "1", "/p", mail),
        "from should come from the index (preserves Display Name <addr>) when present"
    end
  end

  def test_extract_falls_back_to_mail_when_index_blank
    # Empty string from the index counts as "no value" — fall back to mail.
    S.stub(:header_index_value, ->(_eml_id, _name) { "" }) do
      mail = Mail.new { from "fallback@example.com"; to "c@d"; subject "Fallback"; date Time.now.rfc2822 }
      assert_equal "Fallback", S.extract("subject", "1", "/p", mail)
      assert_equal "fallback@example.com", S.extract("from", "1", "/p", mail)
    end
  end

  def test_extract_date_from_mail
    # Scope config to a tmpdir with no #date index so extract falls back to
    # mail.date instead of the real MailMate index. Pin display_timezone to
    # UTC so the assertion holds regardless of the host's local zone — the
    # date and time fields run mail.date through Mailmate.localize.
    Dir.mktmpdir do |dir|
      with_config(env: {
        "MAILMATE_APP_SUPPORT_DIR" => dir,
        "MAILMATE_DISPLAY_TIMEZONE" => "+00:00",
      }) do
        mail = Mail.new { from "a@b"; to "c@d"; subject "x"; date Time.utc(2025, 7, 4).rfc2822 }
        assert_equal "2025-07-04", S.extract("date", "1", "/p", mail)
      end
    end
  end

  def test_extract_direction_inbound
    # The outbound check consults the from header — point at a nonexistent
    # app-support dir so it falls back to mail.from instead of the real index.
    with_config(env: { "MAILMATE_IDENTITIES" => "me@example.com",
                       "MAILMATE_APP_SUPPORT_DIR" => "/nonexistent-mailmate-for-tests" }) do
      mail = Mail.new { from "a@b"; to "me@example.com"; subject "x"; date Time.now.rfc2822 }
      assert_equal "←", S.extract("direction", "1", "/imap/acct/INBOX.mailbox/Messages/1.eml", mail)
    end
  end

  def test_extract_direction_outbound
    with_config(env: { "MAILMATE_IDENTITIES" => "me@example.com" }) do
      mail = Mail.new { from "me@example.com"; to "x@y"; subject "x"; date Time.now.rfc2822 }
      assert_equal "→", S.extract("direction", "1", "/imap/acct/Sent Messages.mailbox/Messages/1.eml", mail)
    end
  end

  def test_extract_archive_flag
    mail = Mail.new { from "a@b"; to "c@d"; subject "x"; date Time.now.rfc2822 }
    assert_equal "A", S.extract("archive", "1", "/imap/acct/Archive.mailbox/Messages/1.eml", mail)
    assert_equal "P", S.extract("archive", "1", "/imap/acct/INBOX.mailbox/Messages/1.eml", mail)
  end

  # ---- fields_tier ----

  def test_fields_tier_index_only
    assert_equal :index, S.fields_tier(%w[id path date time])
  end

  def test_fields_tier_index_when_subject_present
    # subject and the other header-tier output fields now read from MailMate's
    # per-header index, so they no longer force a .eml read.
    assert_equal :index, S.fields_tier(%w[id subject])
  end

  def test_fields_tier_index_for_all_migrated_header_fields
    assert_equal :index, S.fields_tier(%w[id from to cc bcc reply-to subject
                                          message-id message-url references in-reply-to
                                          direction party])
  end

  def test_fields_tier_header_default_for_unknown_field
    # Unknown fields default to :header (the safe tier).
    assert_equal :header, S.fields_tier(%w[id unknown-field])
  end

  # ---- resolve_account ----

  def test_resolve_account_direct_match
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "Messages.noindex", "IMAP", "acct1.imap"))
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir }) do
        assert_equal "acct1.imap", S.resolve_account("acct1.imap")
      end
    end
  end

  def test_resolve_account_email_with_at_sign
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "Messages.noindex", "IMAP", "brian%40example.com@imap.example.com"))
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir }) do
        # `@` is URL-encoded to %40; the user passes the plain email.
        assert_equal "brian%40example.com@imap.example.com", S.resolve_account("brian@example.com")
      end
    end
  end

  def test_resolve_account_unknown
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "Messages.noindex", "IMAP"))
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir }) do
        assert_nil S.resolve_account("nonexistent")
      end
    end
  end

  # ---- resolve_mailbox ----

  def test_resolve_mailbox_all
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "Messages.noindex", "IMAP", "acct1.imap", "INBOX.mailbox", "Messages"))
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir }) do
        dirs, filters = S.resolve_mailbox("all")
        refute_empty dirs
        assert_empty filters
      end
    end
  end

  def test_resolve_mailbox_account_path
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "Messages.noindex", "IMAP", "acct1.imap", "INBOX.mailbox", "Messages"))
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir }) do
        dirs, _ = S.resolve_mailbox("acct1.imap/INBOX")
        assert_equal 1, dirs.size
        assert dirs.first.end_with?("INBOX.mailbox/Messages")
      end
    end
  end

  def test_resolve_mailbox_name_lookup
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "Messages.noindex", "IMAP", "acct1.imap", "INBOX.mailbox", "Messages"))
      FileUtils.mkdir_p(File.join(dir, "Messages.noindex", "IMAP", "acct2.imap", "INBOX.mailbox", "Messages"))
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir }) do
        dirs, _ = S.resolve_mailbox("INBOX")
        assert_equal 2, dirs.size
      end
    end
  end

  # ---- prefilter_pass? ----
  #
  # The header-block prefilter no longer runs for spec matching — filter
  # modifiers now go through MailMate's per-header indexes directly. The
  # prefilter only kicks in for smart-mailbox filters with header literals.

  def test_prefilter_pass_is_noop_without_smart_literals
    # No path read, no exception — returns true unconditionally when there
    # are no smart-mailbox literals to check, regardless of specs.
    assert S.prefilter_pass?("/nonexistent.eml", [[:from, "alice", false]])
    assert S.prefilter_pass?("/nonexistent.eml", [[:body, "anything", false]])
    assert S.prefilter_pass?("/nonexistent.eml", [])
  end
end

# ---- --limit / --limit-by / --sort / --scan-limit -----------------------------
#
# `--limit` is a result cap taken AFTER the full scan (the N newest by
# default); `--scan-limit` is the old early-exit. Fixture: a tmpdir IMAP tree
# of 30 messages whose #date runs OPPOSITE to eml-id order, served through a
# fake #date reader, so "the N newest" is distinguishable from "the first N
# scanned" whatever order readdir happens to use.
class TestCliSearchLimitAndSort < Minitest::Test
  include Mailmate::TestHelpers

  S = Mailmate::CLI::Search

  FakeValueReader = Struct.new(:table) do
    def value_for(id) = table[id]
  end

  # id 1 is the NEWEST message; senders cycle alice/bob/carol by id % 3 so a
  # from-sort has ties to break.
  def with_limit_fixture(count: 30)
    Dir.mktmpdir do |dir|
      msgs = File.join(dir, "Messages.noindex", "IMAP", "acct", "INBOX.mailbox", "Messages")
      FileUtils.mkdir_p(msgs)
      dates = {}
      froms = {}
      (1..count).each do |id|
        t = Time.utc(2026, 1, 1, 12, 0, 0) - ((id == 16 ? 15 : id) * 86_400) # 15 and 16 tie
        dates[id] = t.strftime("%Y-%m-%d %H:%M:%S +0000")
        froms[id] = "#{%w[carol alice bob][id % 3]}@example.com"
        File.write(File.join(msgs, "#{id}.eml"),
                   "From: #{froms[id]}\nTo: me@x\nSubject: s#{id}\nDate: #{t.rfc2822}\n\nbody\n")
      end
      readers = { "#date" => FakeValueReader.new(dates), "from" => FakeValueReader.new(froms) }
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir, "MAILMATE_DISPLAY_TIMEZONE" => "+00:00" }) do
        S.stub(:reader_for, ->(name) { readers[name] }) { yield }
      end
    end
  end

  # Runs mmsearch (filtering disabled unless `query:`); returns [stdout rows, stderr].
  def run_search(fields, *argv, query: "")
    code = nil
    out, err = capture_io { code = S.run([query, fields, *argv, "--no-header", "--no-align"]) }
    assert_equal 0, code, err
    [out.lines.map(&:chomp), err]
  end

  def ids_of(rows) = rows.map { |r| r.split(",").first.to_i }

  # ---- parse_order ----

  def test_parse_order_bare_direction_means_date
    assert_equal({ key: "date", dir: :asc },  S.parse_order("asc"))
    assert_equal({ key: "date", dir: :desc }, S.parse_order("desc"))
    assert_equal :none, S.parse_order("none", allow_none: true)
  end

  def test_parse_order_bare_key_direction_follows_the_key
    assert_equal({ key: "from", dir: :asc },     S.parse_order("from"))
    assert_equal({ key: "date", dir: :desc },    S.parse_order("date"))
    assert_equal({ key: "time", dir: :desc },    S.parse_order("time"))
    assert_equal({ key: "subject", dir: :desc }, S.parse_order("subject:desc"))
    assert_equal({ key: "date", dir: :asc },     S.parse_order("date:asc"))
  end

  def test_parse_order_rejects_unknown_key_and_direction
    assert_raises(OptionParser::InvalidArgument) { S.parse_order("bogus") }
    assert_raises(OptionParser::InvalidArgument) { S.parse_order("from:sideways") }
    assert_raises(OptionParser::InvalidArgument) { S.parse_order("none") } # --limit-by has no none
  end

  def test_run_reports_a_bad_sort_as_a_usage_error_not_a_crash
    code = nil
    _, err = capture_io { code = S.run(["", "--sort", "bogus"]) }
    assert_equal 2, code
    assert_includes err, "--sort bogus"
    assert_includes err, "unknown field"
  end

  # ---- --limit ----

  def test_limit_keeps_the_n_newest_regardless_of_scan_order
    with_limit_fixture do
      rows, err = run_search("id date", "--limit", "10")
      ids = ids_of(rows)
      assert_equal (1..10).to_a, ids.sort, "the ten newest survive, whatever order they were scanned in"
      assert_equal (1..10).to_a.reverse, ids, "default --sort date:asc shows the survivors oldest-first"
      assert_includes err, "[limit] showing 10 of 30 matches (newest first by date)"
      refute_match(/\[limit\]/, rows.join("\n"), "the notice must never reach stdout")
    end
  end

  def test_limit_at_or_above_the_match_count_is_silent
    with_limit_fixture do
      rows, err = run_search("id", "--limit", "30")
      assert_equal 30, rows.size
      assert_empty err
    end
  end

  def test_limit_by_date_asc_keeps_the_n_oldest
    with_limit_fixture do
      rows, err = run_search("id", "--limit", "10", "--limit-by", "date:asc")
      assert_equal (21..30).to_a.reverse, ids_of(rows)
      assert_includes err, "(oldest first by date)"
    end
  end

  # ---- --sort ----

  def test_bare_sort_desc_still_means_date_desc
    with_limit_fixture do
      rows, _ = run_search("id", "--limit", "10", "--sort", "desc")
      assert_equal (1..10).to_a, ids_of(rows)
      rows, _ = run_search("id", "--limit", "10", "--sort", "date")
      assert_equal (1..10).to_a, ids_of(rows), "a bare date key reads newest-first"
    end
  end

  def test_sort_by_from_orders_the_newest_n_by_sender_then_newest_first
    with_limit_fixture do
      # ids 1..9 survive; alice = 1,4,7  bob = 2,5,8  carol = 3,6,9; within a
      # sender the newest (lowest id) comes first, in both directions.
      rows, _ = run_search("id from", "--limit", "9", "--sort", "from")
      assert_equal [1, 4, 7, 2, 5, 8, 3, 6, 9], ids_of(rows)
      rows, _ = run_search("id from", "--limit", "9", "--sort", "from:desc")
      assert_equal [3, 6, 9, 2, 5, 8, 1, 4, 7], ids_of(rows)
    end
  end

  def test_sort_key_that_is_not_an_output_column_is_extracted_for_the_sort
    with_limit_fixture do
      rows, _ = run_search("id", "--limit", "9", "--sort", "from")
      assert_equal [1, 4, 7, 2, 5, 8, 3, 6, 9], ids_of(rows)
      assert_equal ["1"], rows.first.split(","), "the hidden key is not emitted"
    end
  end

  def test_sort_works_when_id_is_not_an_output_column
    with_limit_fixture do
      rows, _ = run_search("date from", "--limit", "3", "--sort", "desc")
      assert_equal ["2025-12-31,alice@example.com", "2025-12-30,bob@example.com", "2025-12-29,carol@example.com"], rows
    end
  end

  def test_sort_none_with_limit_emits_the_survivors_in_scan_order
    with_limit_fixture do
      all, _ = run_search("id", "--sort", "none")
      rows, _ = run_search("id", "--limit", "10", "--sort", "none")
      assert_equal (1..10).to_a, ids_of(rows).sort
      assert_equal ids_of(all).select { |i| i <= 10 }, ids_of(rows)
    end
  end

  # ---- --scan-limit ----

  def test_scan_limit_stops_early_and_says_it_is_a_sample
    with_limit_fixture do
      rows, err = run_search("id", "--scan-limit", "5")
      assert_equal 5, rows.size
      assert_includes err, "[scan-limit] stopped scanning after 5 matches"
      assert_includes err, "not the newest 5"
    end
  end

  def test_scan_cap_silences_the_limit_notice_since_the_total_is_a_sample
    with_limit_fixture do
      rows, err = run_search("id", "--scan-limit", "5", "--limit", "3")
      assert_equal 3, rows.size
      assert_includes err, "[scan-limit]"
      refute_includes err, "[limit]"
    end
  end

  # ---- --offset ----

  def test_offset_pages_the_limit_by_ordering
    with_limit_fixture do
      rows, err = run_search("id", "--limit", "5", "--offset", "5", "--sort", "desc")
      assert_equal [6, 7, 8, 9, 10], ids_of(rows)
      assert_includes err, "[limit] showing 5 of 30 matches, from 6 (newest first by date)"
    end
  end

  def test_offset_without_limit_skips_the_first_n
    with_limit_fixture do
      rows, _ = run_search("id", "--offset", "25", "--sort", "desc")
      assert_equal [26, 27, 28, 29, 30], ids_of(rows)
    end
  end

  def test_offset_past_the_end_is_empty_but_not_a_zero_result
    with_limit_fixture do
      rows, err = run_search("id", "--limit", "5", "--offset", "100")
      assert_empty rows
      assert_includes err, "[limit] showing 0 of 30 matches, from 101"
      assert_equal 1, err.lines.size, "no zero-result hint: the search matched 30"
    end
  end

  def test_pages_partition_because_date_ties_break_by_id
    with_limit_fixture do
      # ids 15 and 16 share a date. Newest-first the tie resolves 16 then
      # 15 every run, so adjacent pages neither overlap nor skip.
      a, _ = run_search("id", "--limit", "2", "--offset", "14", "--sort", "desc")
      b, _ = run_search("id", "--limit", "2", "--offset", "16", "--sort", "desc")
      assert_equal [16, 15], ids_of(a)
      assert_equal [17, 18], ids_of(b)
      # Oldest-first the same tie resolves the other way round.
      old, _ = run_search("id", "--limit", "20")
      assert_equal [15, 16], ids_of(old)[4, 2]
    end
  end

  def test_negative_offset_is_a_usage_error
    code = nil
    _, err = capture_io { code = S.run(["", "--offset", "-1"]) }
    assert_equal 2, code
    assert_includes err, "offset cannot be negative"
  end

  # ---- --stats ----

  def stats_of(err)
    first = err.lines.first.to_s
    assert first.start_with?("stats: "), "stats line must be first on stderr, got: #{err.inspect}"
    JSON.parse(first.delete_prefix("stats: "))
  end

  def test_stats_line_is_first_on_stderr_and_parses
    with_limit_fixture do
      rows, err = run_search("id", "--limit", "3", "--stats", query: "from:alice")
      assert_equal 3, rows.size
      s = stats_of(err)
      assert_equal({ "schema" => 1, "matches" => 10, "returned" => 3, "limit" => 3, "offset" => 0,
                     "limit_by" => "date:desc", "sort" => "date:asc", "scan_limit" => nil,
                     "scan_capped" => false, "query" => "from:alice", "effective_query" => "f alice" }, s)
      assert_includes err.lines[1..].join, "f alice", "the translation notice follows the stats line"
      refute_includes err, "[limit]"
    end
  end

  def test_stats_scan_capped_reports_the_scanned_count_as_the_total
    with_limit_fixture do
      rows, err = run_search("id", "--scan-limit", "5", "--limit", "3", "--stats")
      assert_equal 3, rows.size
      s = stats_of(err)
      assert_equal true, s["scan_capped"]
      assert_equal 5, s["matches"]
      assert_equal 5, s["scan_limit"]
      assert_equal 3, s["returned"]
      refute_includes err, "[scan-limit]"
    end
  end

  def test_stats_carries_offset_and_returned_never_exceeds_matches
    with_limit_fixture do
      _, err = run_search("id", "--limit", "5", "--offset", "28", "--stats")
      s = stats_of(err)
      assert_equal 28, s["offset"]
      assert_equal 2, s["returned"]
      assert_operator s["matches"], :>=, s["returned"]
    end
  end

  def test_no_stats_line_without_the_flag
    with_limit_fixture do
      _, err = run_search("id", "--limit", "3")
      refute_includes err, "stats:"
      assert_includes err, "[limit]"
    end
  end

  def test_stats_with_zero_results_still_emits_the_line
    with_limit_fixture do
      rows, err = run_search("id", "--stats", query: "f nobody")
      assert_empty rows
      s = stats_of(err)
      assert_equal 0, s["matches"]
      assert_equal 0, s["returned"]
    end
  end

  def test_stats_does_not_swallow_stderr_on_a_usage_error
    code = nil
    _, err = capture_io { code = S.run(["", "--sort", "bogus", "--stats"]) }
    assert_equal 2, code
    refute_includes err, "stats:"
    assert_includes err, "unknown field"
  end

  # ---- --format json|yaml ----

  # Runs mmsearch with --format; returns [stdout, stderr, exit code].
  def run_format(format, fields, *argv, query: "")
    code = nil
    out, err = capture_io { code = S.run([query, fields, *argv, "--format", format]) }
    [out, err, code]
  end

  def test_json_format_is_one_document_with_rows_keyed_by_field
    with_limit_fixture do
      out, err, code = run_format("json", "id from", "--limit", "2")
      assert_equal 0, code
      assert_empty err, "everything the run says belongs in the document"
      doc = JSON.parse(out)
      assert_equal 1, doc["schema"]
      assert_equal %w[id from], doc["fields"]
      assert_equal [{ "id" => "2", "from" => "bob@example.com" },
                    { "id" => "1", "from" => "alice@example.com" }], doc["rows"]
      assert_equal 30, doc["stats"]["matches"], "the stats object stands in for the [limit] prose"
      assert_equal 2,  doc["stats"]["returned"]
      assert_equal [], doc["notices"]
    end
  end

  def test_json_format_carries_stderr_notices_one_string_each
    with_limit_fixture do
      out, err, code = run_format("json", "id", query: "from:alice")
      assert_equal 0, code
      assert_empty err
      notices = JSON.parse(out)["notices"]
      assert_equal 1, notices.size, "a multi-line warn is one notice"
      assert_match(/\Atranslated foreign search syntax.*\n.*from:alice/m, notices.first)
    end
  end

  def test_yaml_format_is_the_same_object_as_json
    with_limit_fixture do
      json, = run_format("json", "id from date", "--limit", "3", query: "from:bob")
      yaml, = run_format("yaml", "id from date", "--limit", "3", query: "from:bob")
      assert_equal JSON.parse(json), YAML.safe_load(yaml)
    end
  end

  def test_format_failure_writes_no_document_and_speaks_on_stderr
    with_limit_fixture do
      out, err, code = run_format("json", "id bogus")
      assert_equal 2, code
      assert_empty out
      assert_includes err, "Unknown field(s): bogus"
    end
  end

  def test_format_rejects_an_unknown_value_as_a_usage_error
    _, err, code = run_format("xml", "id")
    assert_equal 2, code
    assert_includes err, "invalid argument: --format xml"
  end

  def test_json_format_survives_a_cell_that_is_not_valid_utf8
    froms = { 1 => "caf\xE9@example.com".b, 2 => "caf\xC3\xA9@example.com".b, 3 => "plain@example.com" }
    Dir.mktmpdir do |dir|
      msgs = File.join(dir, "Messages.noindex", "IMAP", "acct", "INBOX.mailbox", "Messages")
      FileUtils.mkdir_p(msgs)
      dates = {}
      froms.each_key do |id|
        dates[id] = "2026-01-0#{id} 12:00:00 +0000"
        File.write(File.join(msgs, "#{id}.eml"), "From: x@example.com\nSubject: s#{id}\n\nbody\n")
      end
      readers = { "#date" => FakeValueReader.new(dates), "from" => FakeValueReader.new(froms) }
      with_config(env: { "MAILMATE_APP_SUPPORT_DIR" => dir, "MAILMATE_DISPLAY_TIMEZONE" => "+00:00" }) do
        S.stub(:reader_for, ->(name) { readers[name] }) do
          out, err, code = run_format("json", "id from", "--sort", "id:asc")
          assert_equal 0, code, err
          assert_equal ["caf�@example.com", "café@example.com", "plain@example.com"],
                       JSON.parse(out)["rows"].map { _1["from"] },
                       "a stray byte becomes U+FFFD; valid UTF-8 tagged binary passes through"
        end
      end
    end
  end

  def test_document_text_makes_any_cell_safe_for_json
    assert_equal "caf�", S.document_text("caf\xE9".b), "a stray byte becomes U+FFFD"
    assert_equal "café", S.document_text("caf\xC3\xA9".b), "valid UTF-8 tagged binary passes through"
    assert_equal Encoding::UTF_8, S.document_text("plain".b).encoding
    plain = "already fine"
    assert_same plain, S.document_text(plain), "a good cell is not copied"
    assert_nil S.document_text(nil)
    JSON.generate(S.document_text("\xFF\xFE tag".b)) # must not raise
  end

  # ---- argument edges that used to raise or misbehave ----

  def usage_error(*argv)
    code = nil
    out, err = capture_io { code = S.run(argv) }
    assert_equal 2, code, "#{argv.inspect} must be a usage error, got: #{err}"
    assert_empty out
    err
  end

  def test_a_negative_limit_is_a_usage_error_not_an_exception
    assert_includes usage_error("", "id", "--limit", "-5"), "limit cannot be negative"
  end

  def test_a_scan_limit_below_one_is_a_usage_error
    assert_includes usage_error("", "id", "--scan-limit", "0"), "scan-limit must be at least 1"
  end

  def test_an_empty_sort_is_a_usage_error_not_date_descending
    assert_includes usage_error("", "id", "--sort", ""), "empty value"
  end

  def test_limit_zero_returns_no_rows_but_the_true_total
    with_limit_fixture do
      rows, err = run_search("id", "--limit", "0", "--stats")
      assert_empty rows
      assert_equal 30, stats_of(err)["matches"]
    end
  end

  def test_a_blank_fields_list_means_the_default_fields
    with_limit_fixture(count: 2) do
      code = nil
      out, = capture_io { code = S.run(["", "", "--no-align"]) }
      assert_equal 0, code
      assert_equal "id,flags,date,time,dir,party,subject", out.lines.first.chomp
      out, = capture_io { S.run(["", "--fields", "  ", "--no-align"]) }
      assert_equal "id,flags,date,time,dir,party,subject", out.lines.first.chomp
    end
  end
end
