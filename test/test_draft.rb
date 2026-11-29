# frozen_string_literal: true

require_relative "test_helper"
require "mailmate/cli/draft"

class TestDraft < Minitest::Test
  include Mailmate::TestHelpers

  def test_refuses_send_now
    actual = nil
    out, err = capture_subprocess_io { actual = Mailmate::CLI::Draft.run(["-t", "x@y.z", "--send-now"]) }
    assert_equal 2, actual
    assert_match(/refusing --send-now/, err)
    # Never reaches emate, so no send-side output.
    assert_empty out
  end

  # emate (CLI11) reads an option-shaped token as an option wherever it sits
  # and also takes `--flag=value`, so an exact match on "--send-now" was not
  # the guarantee the command promises.
  def test_refuses_send_now_in_any_spelling_and_position
    [["--send-now=true", "-t", "x@y.z"], ["-t", "x@y.z", "--send-now=1"], ["-s", "--send-now"]].each do |argv|
      actual = nil
      out, err = capture_subprocess_io { actual = Mailmate::CLI::Draft.run(argv) }
      assert_equal 2, actual, "mm-draft #{argv.inspect} must be refused"
      assert_match(/refusing --send-now/, err)
      assert_empty out
    end
  end

  def test_delegates_to_send_without_send_now
    # Stub EMATE_PATH to /usr/bin/true so the delegated Send.run exits 0.
    orig = Mailmate::CLI::Send::EMATE_PATH
    Mailmate::CLI::Send.send(:remove_const, :EMATE_PATH)
    Mailmate::CLI::Send.const_set(:EMATE_PATH, "/usr/bin/true")

    actual = nil
    with_stdin("") { capture_subprocess_io { actual = Mailmate::CLI::Draft.run(["-t", "x@y.z"]) } }
    assert_equal 0, actual
  ensure
    Mailmate::CLI::Send.send(:remove_const, :EMATE_PATH)
    Mailmate::CLI::Send.const_set(:EMATE_PATH, orig)
  end
end
