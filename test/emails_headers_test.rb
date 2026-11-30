require 'minitest/autorun'
require 'json'
require 'stringio'

require_relative '../emails'

# Fake Gmail: records the request and answers like Gmail would for a message that has a
# subject, a snippet, a body and a file name, so the test can prove none of them are printed.
class HeadersFakeGmail
  Header = Struct.new(:name, :value)
  Payload = Struct.new(:headers, :filename, :body, :parts)
  Msg = Struct.new(:id, :thread_id, :payload, :snippet, :label_ids)

  attr_reader :calls

  def initialize(headers)
    @headers = headers.map { |n, v| Header.new(n, v) }
    @calls = []
  end

  def get_user_message(user, id, **opts)
    @calls << [user, id, opts]
    # A careless fake: it returns extra headers whatever was asked, like a full read would.
    extra = [Header.new('Subject', 'Secret-Subject-4471'), Header.new('Received', 'by mx')]
    Msg.new(id, 'T1', Payload.new(@headers + extra, 'Secret-File-Name.pdf', 'Secret-Body-9921', []),
            'Secret-Snippet-3318', ['INBOX'])
  end
end

class EmailsHeadersTest < Minitest::Test
  SENT = {
    'Message-Id' => '<abc@mail.gmail.com>',
    'In-Reply-To' => '<orig@example.com>',
    'References' => '<a@x> <orig@example.com>',
    'From' => 'Me <me@gmail.com>',
    'To' => 'Bob <bob@example.com>',
    'Date' => 'Mon, 30 Nov 2026 16:14:00 -0600',
    'X-GXB-Task' => '11498'
  }.freeze

  def run_headers(headers, options = { id: 'MSG1' })
    gmail = HeadersFakeGmail.new(headers)
    cli = GmailCLI.allocate
    cli.instance_variable_set(:@gmail, gmail)
    out = StringIO.new
    $stdout = out
    begin
      cli.headers(options)
    rescue SystemExit
      nil
    ensure
      $stdout = STDOUT
    end
    [gmail, out.string, JSON.parse(out.string.lines.last)]
  end

  def test_asks_gmail_for_metadata_with_only_the_listed_headers
    gmail, = run_headers(SENT)
    user, id, opts = gmail.calls.first
    assert_equal ['me', 'MSG1'], [user, id]
    assert_equal 'metadata', opts[:format]
    assert_equal %w[Message-ID In-Reply-To References From To Cc Date Authentication-Results X-GXB-Task],
                 opts[:metadata_headers]
    assert_equal 1, gmail.calls.size
  end

  def test_prints_the_headers_and_null_for_missing_ones
    _, _, result = run_headers(SENT)
    assert result['ok']
    h = result['data']['headers']
    assert_equal '<abc@mail.gmail.com>', h['Message-ID']
    assert_equal '<orig@example.com>', h['In-Reply-To']
    assert_equal '<a@x> <orig@example.com>', h['References']
    assert_equal '11498', h['X-GXB-Task']
    assert_nil h['Cc']
    assert_nil h['Authentication-Results']
    assert_equal 'MSG1', result['data']['id']
    assert_equal 'T1', result['data']['thread']
  end

  def test_repeated_header_is_an_array
    _, _, result = run_headers(SENT.to_a + [['Authentication-Results', 'mx; dkim=pass'], ['Authentication-Results', 'mx2; spf=pass']])
    assert_equal ['mx; dkim=pass', 'mx2; spf=pass'], result['data']['headers']['Authentication-Results']
  end

  def test_never_prints_subject_snippet_body_or_file_name
    _, raw, result = run_headers(SENT)
    %w[Secret-Subject-4471 Secret-Snippet-3318 Secret-Body-9921 Secret-File-Name].each do |s|
      refute_includes raw, s
    end
    assert_equal %w[headers id thread], result['data'].keys.sort
    refute_includes result['data']['headers'].keys, 'Subject'
    refute_includes result['data']['headers'].keys, 'Received'
  end

  def test_missing_id_is_a_usage_error_and_reads_nothing
    gmail, _, result = run_headers(SENT, {})
    refute result['ok']
    assert_equal 'USAGE', result['code']
    assert_empty gmail.calls
  end
end
