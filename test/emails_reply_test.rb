require 'minitest/autorun'
require 'json'
require 'stringio'
require 'mail'

# Loading emails.rb does not run the CLI (it checks $PROGRAM_NAME).
require_relative '../emails'

# Fake Gmail service: serves one original message and records what would be sent.
class FakeGmail
  Header = Struct.new(:name, :value)
  Payload = Struct.new(:headers)
  Original = Struct.new(:payload, :thread_id)
  Profile = Struct.new(:email_address)
  Result = Struct.new(:id, :thread_id, :label_ids)

  attr_reader :sent_raw, :sent_message
  # readback: :keep (serve the sent copy's own Message-ID), :rewrite (Gmail changed it),
  # :none (no Message-ID header), :fail (the read raises)
  attr_accessor :readback

  def initialize(headers:, own: 'me@gmail.com', thread_id: 'THREAD1')
    @headers = headers.map { |n, v| Header.new(n, v) }
    @own = own
    @thread_id = thread_id
    @readback = :keep
  end

  def get_user_message(_user, id, **_opts)
    return Original.new(Payload.new(@headers), @thread_id) unless id == 'SENT1'

    raise 'read failed' if @readback == :fail

    sent_id = Mail.read_from_string(@sent_raw).message_id
    value = { keep: "<#{sent_id}>", rewrite: '<rewritten@mail.gmail.com>', none: nil }.fetch(@readback)
    Original.new(Payload.new(value ? [Header.new('Message-ID', value)] : []), @thread_id)
  end

  def get_user_profile(_user)
    Profile.new(@own)
  end

  def send_user_message(_user, message, upload_source:, content_type:)
    @sent_message = message
    @sent_raw = File.read(upload_source)
    raise 'wrong content type' unless content_type == 'message/rfc822'

    Result.new('SENT1', message.thread_id, ['SENT'])
  end
end

class EmailsReplyTest < Minitest::Test
  ORIGINAL = {
    'From' => 'Trey Brooks <trey@example.com>',
    'To' => 'Me <me@gmail.com>, Dan Hersh <dan@example.com>',
    'Subject' => 'Plan',
    'Message-ID' => '<orig@example.com>',
    'References' => '<earlier@example.com>'
  }.freeze

  # --task now also calls tasks-cli; these tests must never reach the real one.
  def setup
    @saved_tasks_cli = ENV['GXB_TASKS_CLI']
    ENV['GXB_TASKS_CLI'] = '/usr/bin/false'
  end

  def teardown
    ENV['GXB_TASKS_CLI'] = @saved_tasks_cli
  end

  def run_reply(headers, options, own: 'me@gmail.com')
    gmail = FakeGmail.new(headers: headers, own: own)
    cli = GmailCLI.allocate
    cli.instance_variable_set(:@gmail, gmail)
    out = StringIO.new
    $stdout = out
    begin
      cli.reply({ id: 'MSG1', text: 'Thanks' }.merge(options))
    rescue SystemExit
      nil
    ensure
      $stdout = STDOUT
    end
    [gmail, JSON.parse(out.string.lines.last)]
  end

  def parsed(gmail)
    Mail.read_from_string(gmail.sent_raw)
  end

  def test_reply_without_flags_goes_to_sender_in_thread
    gmail, result = run_reply(ORIGINAL, {})
    assert result['ok']
    mail = parsed(gmail)
    assert_equal ['trey@example.com'], mail.to
    assert_nil mail.cc
    assert_equal 'THREAD1', gmail.sent_message.thread_id
    assert_equal '<orig@example.com>', mail['In-Reply-To'].to_s
    assert_equal '<earlier@example.com> <orig@example.com>', mail['References'].to_s
    assert_equal 'Re: Plan', mail.subject
  end

  def test_reply_with_cc_and_bcc
    gmail, = run_reply(ORIGINAL, { cc: ['dan@example.com,ricky@example.com'], bcc: ['hidden@example.com'] })
    mail = parsed(gmail)
    assert_equal ['trey@example.com'], mail.to
    assert_equal ['dan@example.com', 'ricky@example.com'], mail.cc
    assert_equal ['hidden@example.com'], mail.bcc
  end

  def test_cc_is_deduped_against_to_and_itself_case_insensitively
    gmail, = run_reply(ORIGINAL, { cc: ['TREY@example.com, a@x.com', 'A@X.com'], bcc: ['a@x.com', 'b@x.com'] })
    mail = parsed(gmail)
    assert_equal ['trey@example.com'], mail.to
    assert_equal ['a@x.com'], mail.cc
    assert_equal ['b@x.com'], mail.bcc
  end

  def test_footer_appears_once
    gmail, = run_reply(ORIGINAL, { cc: ['dan@example.com'] })
    assert_equal 1, gmail.sent_raw.scan('Sent from my agent').size
  end

  def test_reply_to_own_message_goes_to_original_recipients
    headers = ORIGINAL.merge('From' => 'Me <me@gmail.com>', 'To' => 'christian@gxb.vc')
    gmail, = run_reply(headers, { cc: ['me@gmail.com'] })
    mail = parsed(gmail)
    assert_equal ['christian@gxb.vc'], mail.to
    assert_equal ['me@gmail.com'], mail.cc
    assert_equal 'THREAD1', gmail.sent_message.thread_id
  end

  def test_reply_to_own_message_matches_address_case_insensitively
    headers = ORIGINAL.merge('From' => 'ME@Gmail.com', 'To' => 'christian@gxb.vc')
    gmail, = run_reply(headers, {})
    assert_equal ['christian@gxb.vc'], parsed(gmail).to
  end

  def test_attachment_is_attached_and_thread_kept
    path = File.join(Dir.tmpdir, 'reply-test-note.txt')
    File.write(path, 'hello attachment')
    gmail, = run_reply(ORIGINAL, { cc: ['dan@example.com'], attachments: [path] })
    mail = parsed(gmail)
    assert_equal ['reply-test-note.txt'], mail.attachments.map(&:filename)
    assert_equal 'hello attachment', mail.attachments.first.decoded
    assert_equal 'THREAD1', gmail.sent_message.thread_id
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  def run_cli(command, options, readback: :keep)
    gmail = FakeGmail.new(headers: ORIGINAL)
    gmail.readback = readback
    cli = GmailCLI.allocate
    cli.instance_variable_set(:@gmail, gmail)
    out = StringIO.new
    $stdout = out
    begin
      cli.public_send(command, options)
    rescue SystemExit
      nil
    ensure
      $stdout = STDOUT
    end
    [gmail, JSON.parse(out.string.lines.last)]
  end

  def test_send_sets_message_id_and_prints_ids
    gmail, result = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello' })
    assert result['ok']
    data = result['data']
    sent_id = "<#{parsed(gmail).message_id}>"
    assert_match(/\A<gxb-[0-9a-f]{32}@gmail\.com>\z/, sent_id)
    assert_equal sent_id, data['message_id']
    assert_equal true, data['message_id_confirmed']
    assert_equal 'SENT1', data['id']
    assert_nil gmail.sent_message.thread_id
    assert_nil data['thread']
  end

  def test_reply_sets_message_id_and_keeps_thread_headers
    gmail, result = run_reply(ORIGINAL, {})
    data = result['data']
    assert_equal "<#{parsed(gmail).message_id}>", data['message_id']
    assert_equal true, data['message_id_confirmed']
    assert_equal 'THREAD1', data['thread']
    assert_equal '<orig@example.com>', parsed(gmail)['In-Reply-To'].to_s
  end

  def test_each_send_gets_a_new_message_id
    _, first = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello' })
    _, second = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello' })
    refute_equal first['data']['message_id'], second['data']['message_id']
  end

  def test_changed_message_id_is_reported_not_hidden
    gmail, result = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello' }, readback: :rewrite)
    data = result['data']
    assert result['ok']
    assert_equal '<rewritten@mail.gmail.com>', data['message_id']
    assert_equal "<#{parsed(gmail).message_id}>", data['message_id_set']
    assert_equal false, data['message_id_confirmed']
    assert data['warning']
  end

  def test_missing_or_failed_readback_still_reports_the_send
    %i[none fail].each do |mode|
      gmail, result = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello' }, readback: mode)
      assert result['ok']
      assert_equal "<#{parsed(gmail).message_id}>", result['data']['message_id']
      assert_equal false, result['data']['message_id_confirmed']
      assert result['data']['warning']
    end
  end

  def test_task_adds_header_only_on_send
    gmail, = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello', task: '11498' })
    mail = parsed(gmail)
    assert_equal '11498', mail['X-GXB-Task'].to_s
    assert_equal 'Hi', mail.subject
    assert_equal 1, gmail.sent_raw.scan('11498').size
  end

  def test_task_adds_header_on_reply_and_drops_hash
    gmail, = run_reply(ORIGINAL, { task: '#11498' })
    mail = parsed(gmail)
    assert_equal '11498', mail['X-GXB-Task'].to_s
    assert_equal 'Re: Plan', mail.subject
  end

  def test_no_task_means_no_header
    gmail, = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello' })
    assert_nil parsed(gmail)['X-GXB-Task']
  end

  def test_bad_task_sends_nothing
    ['abc', '12 34', '1\nBcc: x@y.z', ''].each do |bad|
      gmail, result = run_cli(:send_email, { to: 'a@example.com', subject: 'Hi', text: 'Hello', task: bad })
      refute result['ok']
      assert_equal 'USAGE', result['code']
      assert_nil gmail.sent_raw
    end
  end

  def test_invalid_cc_sends_nothing
    gmail, result = run_reply(ORIGINAL, { cc: ['<<not valid'] })
    refute result['ok']
    assert_nil gmail.sent_raw
  end
end
