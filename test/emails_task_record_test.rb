require 'minitest/autorun'
require 'json'
require 'stringio'
require 'tmpdir'
require 'mail'

require_relative '../emails'
require_relative 'emails_reply_test' # FakeGmail

# --task N on send and reply: after the send, the CLI calls `tasks-cli --profile email-recorder:gmail emails record`
# with the Message-ID read back from the sent copy, the Gmail ids and the recipient domains only. A record failure
# is a warning and never fails the send. A fake tasks-cli (a script that logs its arguments) stands in for the real one.
class EmailsTaskRecordTest < Minitest::Test
  # A new mail has no thread yet; Gmail answers with the one it made.
  class ThreadedGmail < FakeGmail
    def send_user_message(user, message, **opts)
      result = super
      result.thread_id ||= 'THREAD-NEW'
      result
    end
  end

  ORIGINAL = {
    'From' => 'Trey Brooks <trey@Example.com>',
    'To' => 'Me <me@gmail.com>',
    'Subject' => 'Plan',
    'Message-ID' => '<orig@example.com>'
  }.freeze

  def setup
    @dir = Dir.mktmpdir('gmail-task-record')
    @log = File.join(@dir, 'calls.jsonl')
    @fake = File.join(@dir, 'fake-tasks-cli')
    File.write(@fake, <<~RUBY)
      #!/usr/bin/env ruby
      require 'json'
      File.open(ENV.fetch('FAKE_LOG'), 'a') { |f| f.puts(JSON.generate(ARGV)) }
      puts ENV['FAKE_OUT'] if ENV['FAKE_OUT']
      exit ENV.fetch('FAKE_EXIT', '0').to_i
    RUBY
    File.chmod(0o755, @fake)
    @saved = ENV.to_h.slice('GXB_TASKS_CLI', 'FAKE_LOG', 'FAKE_OUT', 'FAKE_EXIT')
    ENV['GXB_TASKS_CLI'] = @fake
    ENV['FAKE_LOG'] = @log
    ENV['FAKE_OUT'] = JSON.generate(ok: true, data: { id: 'row1', taskID: 'u1' })
    ENV['FAKE_EXIT'] = '0'
  end

  def teardown
    %w[GXB_TASKS_CLI FAKE_LOG FAKE_OUT FAKE_EXIT].each { |k| ENV.delete(k) }
    ENV.update(@saved)
    FileUtils.rm_rf(@dir)
  end

  def calls
    File.exist?(@log) ? File.readlines(@log).map { |l| JSON.parse(l) } : []
  end

  # Runs a command, returns [gmail, parsed stdout line, stderr text].
  def run_command(name, options, readback: :keep)
    gmail = ThreadedGmail.new(headers: ORIGINAL, own: 'me@gmail.com')
    gmail.readback = readback
    cli = GmailCLI.allocate
    cli.instance_variable_set(:@gmail, gmail)
    out = StringIO.new
    err = StringIO.new
    $stdout = out
    $stderr = err
    begin
      cli.public_send(name, options)
    rescue SystemExit
      nil
    ensure
      $stdout = STDOUT
      $stderr = STDERR
    end
    [gmail, JSON.parse(out.string.lines.last), err.string]
  end

  def send_options(extra = {})
    { to: 'cgenco@mail.grokbot.com', subject: 'Tasks email-replies test', text: 'Test', task: '11498' }.merge(extra)
  end

  def test_send_with_task_records_the_confirmed_message_id_and_domains_only
    gmail, result, = run_command(:send_email, send_options(cc: ['Dan <dan@Example.com>'], bcc: ['a@gxb.vc, b@gxb.vc']))
    assert result['ok']
    sent_id = Mail.read_from_string(gmail.sent_raw).message_id
    argv = calls.fetch(0)
    assert_equal ['--profile', 'email-recorder:gmail', 'emails', 'record', '11498', '--account', 'gmail',
                  "--sent-message-id=<#{sent_id}>", '--provider-message-id=SENT1', '--thread-id=THREAD-NEW',
                  '--recipient-domains=example.com,gxb.vc,mail.grokbot.com'], argv
    assert_equal({ 'recorded' => true, 'id' => 'row1' }, result['data']['task_record'])
    assert argv.none? { |a| a.include?('cgenco') || a.include?('dan@') }
  end

  def test_the_thread_id_is_passed
    _, result, = run_command(:send_email, send_options)
    assert_equal 1, calls.length
    assert_equal result['data']['thread'], calls.first.find { |a| a.start_with?('--thread-id=') }.delete_prefix('--thread-id=')
  end

  def test_when_gmail_rewrites_the_message_id_the_sent_copys_id_is_recorded
    gmail, result, = run_command(:send_email, send_options, readback: :rewrite)
    set = Mail.read_from_string(gmail.sent_raw).message_id
    argv = calls.fetch(0)
    assert_includes argv, '--sent-message-id=<rewritten@mail.gmail.com>'
    refute argv.any? { |a| a.include?(set) }, 'the Message-ID we set is never recorded'
    assert_equal true, result['data']['task_record']['recorded']
  end

  def test_nothing_is_recorded_when_the_sent_copy_cannot_be_read_back
    %i[none fail].each do |mode|
      File.delete(@log) if File.exist?(@log)
      _, result, err = run_command(:send_email, send_options, readback: mode)
      assert result['ok'], 'the send still succeeded'
      assert_empty calls, "readback #{mode}"
      assert_equal false, result['data']['task_record']['recorded']
      assert_includes err, 'Warning:'
    end
  end

  def test_a_failing_tasks_cli_is_a_warning_and_the_send_succeeds
    ENV['FAKE_OUT'] = JSON.generate(ok: false, error: 'Key is revoked', code: 'unauthorized')
    ENV['FAKE_EXIT'] = '1'
    _, result, err = run_command(:send_email, send_options)
    assert result['ok']
    assert_equal 'SENT1', result['data']['id']
    assert_equal false, result['data']['task_record']['recorded']
    assert_includes result['data']['task_record']['warning'], 'unauthorized'
    assert_includes err, 'The email was sent.'
  end

  def test_garbage_output_and_a_missing_tasks_cli_are_warnings_too
    ENV['FAKE_OUT'] = 'not json'
    _, result, = run_command(:send_email, send_options)
    assert result['ok']
    assert_equal false, result['data']['task_record']['recorded']

    ENV['GXB_TASKS_CLI'] = File.join(@dir, 'no-such-tasks-cli')
    _, result, err = run_command(:send_email, send_options)
    assert result['ok']
    assert_equal false, result['data']['task_record']['recorded']
    assert_includes err, 'Warning:'
  end

  def test_without_task_nothing_is_called_and_the_summary_has_no_record
    _, result, = run_command(:send_email, send_options(task: nil))
    assert result['ok']
    assert_empty calls
    refute result['data'].key?('task_record')
  end

  def test_a_bad_task_number_stops_before_the_send
    gmail, result, = run_command(:send_email, send_options(task: 'abc'))
    refute result['ok']
    assert_nil gmail.sent_raw
    assert_empty calls
  end

  def test_reply_with_task_records_domains_from_to_cc_and_bcc
    gmail, result, = run_command(:reply, { id: 'MSG1', text: 'Thanks', task: '#11498',
                                           cc: ['dan@Other.org'], bcc: ['hidden@gxb.vc'] })
    assert result['ok']
    argv = calls.fetch(0)
    assert_includes argv, '11498'
    assert_includes argv, '--recipient-domains=example.com,gxb.vc,other.org'
    assert_includes argv, "--sent-message-id=<#{Mail.read_from_string(gmail.sent_raw).message_id}>"
    assert argv.none? { |a| a.include?('trey') || a.include?('hidden') }
  end
end
