#!/usr/bin/env ruby
# tools/google/emails.rb
#
# Purpose:
#   Gmail CLI with CRUD operations for emails. Outputs compact JSON for LLM parsing.
#
# Usage:
#   bundle exec ruby tools/google/emails.rb <command> [options]
#
# Commands:
#   list         - List messages (--label, --q, --limit, --page-token)
#   starred      - List starred messages (--limit, --page-token)
#   get          - Get full message (--id)
#   headers      - Print only the reply-matching headers of a message (--id)
#   thread       - Get all messages in a thread (--id)
#   send         - Send email (--to, --subject, --text, --html, --cc, --bcc, --attachment, --task)
#   reply        - Reply in the thread (--id, --text, --html, --cc, --bcc, --attachment, --task)
#   draft        - Create draft reply (--id, --text, --html) or new draft (--to, --subject, --text)
#   drafts list  - List drafts (--limit, --page-token)
#   drafts send  - Send an existing draft (--id)
#   delete-draft - Delete a draft (--id)
#   star         - Star message (--id)
#   unstar       - Unstar message (--id)
#   read         - Mark message as read (--id)
#   unread       - Mark message as unread (--id)
#   archive      - Archive message (--id)
#   spam         - Mark message as spam (--id)
#   trash        - Trash message (--id)
#   attachment   - Download attachment (--message-id, --attachment-id, --output)
#   labels       - List labels (--list) or create (--create NAME)
#   search       - Alias for list --q
#
# Environment:
#   - GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, GOOGLE_REFRESH_TOKEN (OAuth)
#   - Or GOOGLE_SERVICE_ACCOUNT_JSON / GOOGLE_CREDENTIALS_JSON
#
# Safety:
#   - send/reply/archive/trash are destructive; no --dry-run yet
#
# Notes:
#   - Outputs single-line JSON to stdout, logs to stderr

require 'json'
require 'optparse'
require 'base64'
require 'stringio'
require 'tempfile'
require 'securerandom'
require 'open3'
require 'timeout'
require 'mail'
require_relative 'lib/google_client'

class GmailCLI
  METADATA_HEADERS = %w[From To Cc Subject Date Message-ID References].freeze

  def initialize(profile: nil)
    @gmail = GoogleClient.gmail_service(profile: profile)
  end

  # ── Output ──

  def success(data)
    puts JSON.generate(ok: true, data: data)
    exit 0
  end

  def error(msg, code = 'ERROR', details = nil)
    puts JSON.generate(ok: false, error: msg, code: code, details: details)
    exit 1
  end

  # ── Commands: listing ──

  def list(options)
    label = options[:label] || (options[:q] ? nil : 'INBOX')
    limit = options[:limit] || 20

    list_opts = { max_results: limit }
    list_opts[:label_ids] = [label] if label
    list_opts[:q] = options[:q] if options[:q]
    list_opts[:page_token] = options[:page_token] if options[:page_token]

    result = @gmail.list_user_messages('me', **list_opts)
    ids = (result.messages || []).map(&:id)
    messages = batch_fetch_metadata(ids)

    success(messages: messages, next_page_token: result.next_page_token)
  end

  def starred(options)
    limit = options[:limit] || 20

    list_opts = { label_ids: ['STARRED'], max_results: limit }
    list_opts[:page_token] = options[:page_token] if options[:page_token]

    result = @gmail.list_user_messages('me', **list_opts)
    ids = (result.messages || []).map(&:id)
    messages = batch_fetch_metadata(ids)

    success(messages: messages, next_page_token: result.next_page_token)
  end

  # ── Commands: reading ──

  def get(options)
    error('Missing --id', 'USAGE') unless options[:id]

    msg = @gmail.get_user_message('me', options[:id], format: 'full')
    success(extract_message(msg, full: true))
  end

  # The only headers `headers` ever asks for or prints. No body, subject, snippet or file name.
  HEADER_READ_NAMES = %w[Message-ID In-Reply-To References From To Cc Date Authentication-Results X-GXB-Task].freeze

  # Header-only read for reply matching. Asks Gmail for format=metadata with exactly these
  # headers, and prints only these (a value is a string, an array when the header repeats,
  # or null when absent). Never fetches a body and never prints a subject or snippet.
  def headers(options)
    error('Missing --id', 'USAGE') unless options[:id]

    msg = @gmail.get_user_message('me', options[:id], format: 'metadata',
                                  metadata_headers: HEADER_READ_NAMES)
    found = msg.payload&.headers || []
    printed = HEADER_READ_NAMES.to_h do |name|
      values = found.select { |h| h.name.to_s.casecmp(name).zero? }.map(&:value)
      [name, values.size > 1 ? values : values.first]
    end
    success(id: msg.id, thread: msg.thread_id, headers: printed)
  end

  def thread(options)
    error('Missing --id', 'USAGE') unless options[:id]

    thread = @gmail.get_user_thread('me', options[:id], format: 'full')
    messages = (thread.messages || []).map { |msg| extract_message(msg, full: true) }

    success(thread_id: thread.id, message_count: messages.size, messages: messages)
  end

  def attachment(options)
    error('Missing --message-id', 'USAGE') unless options[:message_id]
    error('Missing --attachment-id', 'USAGE') unless options[:attachment_id]

    att = @gmail.get_user_message_attachment('me', options[:message_id], options[:attachment_id])

    if options[:output]
      data = decode_attachment(att.data)
      File.binwrite(options[:output], data)
      success(saved: options[:output], size: data.bytesize)
    else
      success(data: att.data, size: att.size)
    end
  end

  # ── Commands: sending ──

  def send_email(options)
    error('Missing --to', 'USAGE') unless options[:to]
    error('Missing --subject', 'USAGE') unless options[:subject]
    task = task_number(options[:task])

    result = send_message(
      to: options[:to], subject: options[:subject],
      text: options[:text], html: options[:html],
      cc: options[:cc], bcc: options[:bcc],
      attachments: options[:attachments], task: task
    )

    success(finish_send(result, task, options[:to], options[:cc], options[:bcc]))
  end

  def reply(options)
    error('Missing --id', 'USAGE') unless options[:id]
    task = task_number(options[:task])

    original = @gmail.get_user_message('me', options[:id], format: 'metadata',
                                       metadata_headers: %w[From To Subject Message-ID References])
    headers = original.payload&.headers || []
    subject = header(headers, 'Subject')
    subject = "Re: #{subject}" unless subject&.start_with?('Re:')
    message_id = header(headers, 'Message-ID')
    refs = [header(headers, 'References'), message_id].compact.join(' ')

    to = reply_to_addresses(headers)
    cc = extra_addresses(options[:cc], taken: to)
    bcc = extra_addresses(options[:bcc], taken: to + cc)

    result = send_message(
      to: to, subject: subject,
      text: options[:text], html: options[:html],
      cc: cc.empty? ? nil : cc, bcc: bcc.empty? ? nil : bcc,
      in_reply_to: message_id, references: refs,
      thread_id: original.thread_id,
      attachments: options[:attachments], task: task
    )

    success(finish_send(result, task, to, cc, bcc))
  end

  # ── Commands: drafts ──

  def draft(options)
    if options[:id]
      draft_reply(options)
    elsif options[:to] && options[:subject]
      draft_new(options)
    else
      error('Provide --id (reply draft) or --to and --subject (new draft)', 'USAGE')
    end
  end

  def drafts_list(options)
    limit = options[:limit] || 20
    list_opts = { max_results: limit }
    list_opts[:page_token] = options[:page_token] if options[:page_token]

    result = @gmail.list_user_drafts('me', **list_opts)

    drafts = (result.drafts || []).map do |d|
      full_draft = @gmail.get_user_draft('me', d.id, format: 'metadata')
      msg = extract_message(full_draft.message)
      { draft_id: full_draft.id, message: msg }
    end

    success(drafts: drafts, next_page_token: result.next_page_token)
  end

  def drafts_send(options)
    error('Missing --id (draft_id)', 'USAGE') unless options[:id]

    draft_obj = Google::Apis::GmailV1::Draft.new(id: options[:id])
    result = @gmail.send_user_draft('me', draft_obj)
    success(id: result.id, thread: result.thread_id, labels: result.label_ids)
  end

  def delete_draft(options)
    error('Missing --id (draft_id)', 'USAGE') unless options[:id]

    @gmail.delete_user_draft('me', options[:id])
    success(deleted: options[:id])
  end

  # ── Commands: label modifications ──

  def star(options)
    modify_labels(options, add: ['STARRED'])
  end

  def unstar(options)
    modify_labels(options, remove: ['STARRED'])
  end

  def mark_read(options)
    modify_labels(options, remove: ['UNREAD'])
  end

  def mark_unread(options)
    modify_labels(options, add: ['UNREAD'])
  end

  def archive(options)
    modify_labels(options, remove: ['INBOX'])
  end

  def spam(options)
    modify_labels(options, add: ['SPAM'], remove: ['INBOX'])
  end

  def trash(options)
    error('Missing --id or --thread', 'USAGE') unless options[:id] || options[:thread]
    error('Provide only one of --id or --thread', 'USAGE') if options[:id] && options[:thread]

    if options[:thread]
      result = @gmail.trash_user_thread('me', options[:thread])
      success(id: result.id, messages: result.messages&.map(&:id))
    else
      result = @gmail.trash_user_message('me', options[:id])
      success(id: result.id, labels: result.label_ids)
    end
  end

  # ── Commands: labels ──

  def labels(options)
    if options[:create]
      label = Google::Apis::GmailV1::Label.new(name: options[:create])
      result = @gmail.create_user_label('me', label)
      success(id: result.id, name: result.name)
    else
      result = @gmail.list_user_labels('me')
      labels = (result.labels || []).map { |l| { id: l.id, name: l.name } }
      success(labels: labels)
    end
  end

  private

  # ── Message extraction ──

  def header(headers, name)
    h = headers&.find { |hdr| hdr.name.casecmp(name).zero? }
    h&.value
  end

  def extract_message(msg, full: false)
    headers = msg.payload&.headers || []
    result = {
      id: msg.id,
      thread: msg.thread_id,
      from: header(headers, 'From'),
      to: header(headers, 'To'),
      cc: header(headers, 'Cc'),
      subj: header(headers, 'Subject'),
      date: header(headers, 'Date'),
      snippet: msg.snippet,
      labels: msg.label_ids || []
    }

    if full
      result[:text] = extract_body(msg.payload, 'text/plain')
      result[:html] = extract_body(msg.payload, 'text/html')
      atts = extract_attachment_metadata(msg.payload)
      result[:attachments] = atts unless atts.empty?
    end

    result
  end

  def extract_body(payload, mime_type)
    return nil unless payload

    if payload.mime_type == mime_type && payload.body&.data
      return decode_body_data(payload.body.data)
    end

    (payload.parts || []).each do |part|
      body = extract_body(part, mime_type)
      return body if body
    end

    nil
  end

  def extract_attachment_metadata(payload, list = [])
    return list unless payload

    if payload.filename && !payload.filename.empty? && payload.body&.attachment_id
      list << {
        id: payload.body.attachment_id,
        filename: payload.filename,
        mime_type: payload.mime_type,
        size: payload.body.size
      }
    end

    (payload.parts || []).each { |part| extract_attachment_metadata(part, list) }
    list
  end

  # ── Decoding ──

  def decode_body_data(data)
    return nil unless data

    if data.length > 100 && data.match?(/\A[A-Za-z0-9+\/_-]*=*\z/)
      begin
        padded = data + '=' * ((4 - data.length % 4) % 4)
        decoded = Base64.urlsafe_decode64(padded)
        return decoded.dup.force_encoding('UTF-8').scrub('?')
      rescue ArgumentError
        # Not valid base64, treat as plain text
      end
    end

    data.dup.force_encoding('UTF-8').scrub('?')
  end

  def decode_attachment(data)
    # The Google API Ruby client may return already-decoded binary data
    # or base64url-encoded strings depending on the version
    if data.encoding == Encoding::ASCII_8BIT || data.bytes.any? { |b| b > 127 }
      data
    else
      padded = data + '=' * ((4 - data.length % 4) % 4)
      Base64.urlsafe_decode64(padded)
    end
  rescue ArgumentError
    # If base64 decode fails, assume it's already raw binary
    data
  end

  # ── Batch fetching ──

  def batch_fetch_metadata(message_ids)
    return [] if message_ids.empty?

    messages = []
    message_ids.each_slice(100) do |batch_ids|
      @gmail.batch do |svc|
        batch_ids.each do |mid|
          svc.get_user_message('me', mid, format: 'metadata',
                               metadata_headers: METADATA_HEADERS) do |msg, err|
            messages << extract_message(msg) unless err
          end
        end
      end
    end
    messages
  end

  # ── Reply addressing ──

  # Where a reply goes. Replying to someone else's message: the sender (Reply-To
  # first), as before. Replying to a message you sent yourself: the original
  # recipients, as Gmail does. Without this a reply to your own message went to yourself.
  def reply_to_addresses(headers)
    sender = header(headers, 'Reply-To') || header(headers, 'From')
    from_addr = parse_addresses(header(headers, 'From')).first
    own = own_email
    if own && from_addr && from_addr.address.casecmp?(own) && !header(headers, 'Reply-To')
      original_to = parse_addresses(header(headers, 'To'))
      return original_to.map(&:to_s) unless original_to.empty?
    end
    parse_addresses(sender).map(&:to_s)
  end

  def own_email
    @own_email ||= @gmail.get_user_profile('me').email_address
  end

  # Added --cc/--bcc addresses, split on commas, with addresses that are already
  # in `taken` (or repeated) left out. Compared case-insensitively.
  def extra_addresses(value, taken: [])
    seen = taken.flat_map { |t| parse_addresses(t) }.map { |a| a.address.downcase }
    Array(value).flat_map { |v| parse_addresses(v) }.each_with_object([]) do |addr, list|
      next if seen.include?(addr.address.downcase)

      seen << addr.address.downcase
      list << addr.to_s
    end
  end

  def parse_addresses(value)
    return [] if value.nil? || value.to_s.strip.empty?

    Mail::AddressList.new(value.to_s).addresses
  rescue Mail::Field::ParseError => e
    error("Invalid email address: #{value}", 'USAGE', e.message)
  end

  # ── Email building ──

  # Every email this CLI sends (send, reply) ends with this footer, so readers
  # can tell agent-written email from email Christian typed himself. Same idea
  # as the robot emoji in slack-cli and imessages-cli. Drafts get no footer,
  # because a person reviews and sends those. There is deliberately no opt-out.
  AGENT_FOOTER = "Sent from my agent \u{1F916}"
  AGENT_FOOTER_HTML = %(<div style="color:#888888;font-size:12px">#{AGENT_FOOTER}</div>)

  def with_footer_text(text)
    return text if text&.include?(AGENT_FOOTER)
    return AGENT_FOOTER if text.nil? || text.strip.empty?

    "#{text.rstrip}\n\n#{AGENT_FOOTER}"
  end

  def with_footer_html(html)
    return html if html.include?(AGENT_FOOTER)

    footer = "<br><br>#{AGENT_FOOTER_HTML}"
    html.match?(%r{</body>}i) ? html.sub(%r{</body>}i) { "#{footer}</body>" } : "#{html}#{footer}"
  end

  TASK_HEADER = 'X-GXB-Task'

  # --task ID: a task number (digits only; a leading # is dropped). It goes into
  # the X-GXB-Task header only, never into the subject or the body.
  def task_number(value)
    return nil if value.nil?

    number = value.to_s.strip.sub(/\A#/, '')
    error("Invalid --task: #{value} (use the task number, digits only)", 'USAGE') unless number.match?(/\A\d+\z/)
    number
  end

  # Our own RFC Message-ID, set before the send so we know it without a read.
  # Random, and it appears only in mail we send. Domain is the sender's own.
  def new_message_id
    domain = own_email.to_s.split('@', 2)[1]
    domain = 'gxb.vc' if domain.nil? || domain.empty?
    "<gxb-#{SecureRandom.hex(16)}@#{domain}>"
  end

  # Output of send and reply. Reads the sent copy back to check that Gmail kept
  # our Message-ID. If the read fails or the id differs, the mail is already
  # sent: report what we know and say so, never raise.
  def sent_summary(result, message_id)
    summary = { message_id: message_id, id: result.id, thread: result.thread_id, labels: result.label_ids }
    begin
      sent = @gmail.get_user_message('me', result.id, format: 'metadata', metadata_headers: %w[Message-ID])
      actual = header(sent.payload&.headers || [], 'Message-ID')
      if actual.nil?
        summary[:message_id_confirmed] = false
        summary[:warning] = 'Sent copy has no Message-ID header; the printed message_id is the one we set'
      elsif actual.strip == message_id
        summary[:message_id_confirmed] = true
      else
        summary[:message_id] = actual.strip
        summary[:message_id_confirmed] = false
        summary[:message_id_set] = message_id
        summary[:warning] = 'Gmail changed the Message-ID; message_id is the one on the sent copy'
      end
    rescue StandardError => e
      summary[:message_id_confirmed] = false
      summary[:warning] = "Could not read the sent copy back: #{e.class}"
    end
    summary
  end

  TASKS_CLI_ENV = 'GXB_TASKS_CLI'
  RECORD_TIMEOUT = 30

  # The printed summary, plus (with --task) the record of the send on the task. The mail is already sent
  # here, so a record failure is only a warning: on stderr and in the summary, never an error.
  def finish_send(sent, task, *recipient_lists)
    summary = sent_summary(*sent)
    summary[:task_record] = record_on_task(summary, task, recipient_lists) if task
    summary
  end

  # Calls `tasks-cli --profile email-recorder:gmail emails record` with the Message-ID read back from the
  # sent copy (never the one we set when the read-back failed), the Gmail ids and the recipient DOMAINS only.
  def record_on_task(summary, task, recipient_lists)
    unless summary[:message_id_confirmed] || summary[:message_id_set]
      return record_warning('no Message-ID was read back from the sent copy, so nothing was recorded on the task')
    end

    domains = recipient_lists.flat_map { |list| Array(list).flat_map { |v| parse_addresses(v) } }
                             .map { |a| a.address.to_s.split('@', 2)[1].to_s.downcase }.reject(&:empty?).uniq.sort
    argv = [ENV[TASKS_CLI_ENV].to_s.empty? ? 'tasks-cli' : ENV[TASKS_CLI_ENV],
            '--profile', 'email-recorder:gmail', 'emails', 'record', task, '--account', 'gmail',
            "--sent-message-id=#{summary[:message_id]}", "--provider-message-id=#{summary[:id]}",
            "--thread-id=#{summary[:thread]}", "--recipient-domains=#{domains.join(',')}"]
    stdout, _stderr, status = Timeout.timeout(RECORD_TIMEOUT) { Open3.capture3(*argv) }
    answer = JSON.parse(stdout.to_s.lines.last.to_s)
    return { recorded: true, id: answer.dig('data', 'id') } if status.success? && answer['ok']

    record_warning("tasks-cli did not record the send: #{answer['code']} #{answer['error']}".strip[0, 300])
  rescue StandardError => e
    record_warning("could not record the send on the task: #{e.class}")
  end

  def record_warning(text)
    warn "Warning: #{text}. The email was sent."
    { recorded: false, warning: text }
  end

  # Returns [result, message_id].
  def send_message(to:, subject:, text: nil, html: nil, cc: nil, bcc: nil,
                   in_reply_to: nil, references: nil, thread_id: nil, attachments: nil, task: nil)
    html = with_footer_html(html) if html
    text = with_footer_text(text) if text || !html
    message_id = new_message_id
    mail = build_mail(to: to, subject: subject, text: text, html: html,
                      cc: cc, bcc: bcc, in_reply_to: in_reply_to, references: references,
                      attachments: attachments, message_id: message_id, task: task)

    tmpfile = Tempfile.new(['gmail', '.eml'])
    tmpfile.write(mail.to_s)
    tmpfile.close

    msg = Google::Apis::GmailV1::Message.new
    msg.thread_id = thread_id if thread_id
    result = @gmail.send_user_message('me', msg, upload_source: tmpfile.path, content_type: 'message/rfc822')
    [result, message_id]
  ensure
    tmpfile&.unlink
  end

  def build_mail(to:, subject:, text: nil, html: nil, cc: nil, bcc: nil,
                 in_reply_to: nil, references: nil, attachments: nil, message_id: nil, task: nil)
    mail = Mail.new
    mail.message_id = message_id if message_id
    mail[TASK_HEADER] = task if task
    mail.to = to
    mail.subject = subject
    mail.cc = cc if cc
    if bcc
      mail.bcc = bcc
      # The mail gem leaves Bcc out of the raw message by default, so Gmail never saw it.
      mail.header[:bcc].include_in_headers = true
    end
    mail['In-Reply-To'] = in_reply_to if in_reply_to
    mail['References'] = references if references

    if html && text
      mail.text_part = Mail::Part.new(body: text, content_type: 'text/plain; charset=UTF-8')
      mail.html_part = Mail::Part.new(body: html, content_type: 'text/html; charset=UTF-8')
    elsif html
      mail.body = html
      mail.content_type = 'text/html; charset=UTF-8'
    else
      mail.body = text || ''
      mail.content_type = 'text/plain; charset=UTF-8'
    end

    attach_files(mail, attachments)

    mail
  end

  def attach_files(mail, attachments)
    Array(attachments).each do |path|
      error("Attachment not found: #{path}", 'USAGE') unless File.file?(path)
      mail.add_file(path)
    end
  end

  # ── Label modification helper ──

  def modify_labels(options, add: nil, remove: nil)
    error('Missing --id or --thread', 'USAGE') unless options[:id] || options[:thread]
    error('Provide only one of --id or --thread', 'USAGE') if options[:id] && options[:thread]

    params = {}
    params[:add_label_ids] = add if add
    params[:remove_label_ids] = remove if remove

    if options[:thread]
      mod = Google::Apis::GmailV1::ModifyThreadRequest.new(**params)
      result = @gmail.modify_thread('me', options[:thread], mod)
      success(id: result.id, messages: result.messages&.map(&:id))
    else
      mod = Google::Apis::GmailV1::ModifyMessageRequest.new(**params)
      result = @gmail.modify_message('me', options[:id], mod)
      success(id: result.id, labels: result.label_ids)
    end
  end

  # ── Draft helpers ──

  def draft_reply(options)
    original = @gmail.get_user_message('me', options[:id], format: 'metadata',
                                       metadata_headers: %w[From To Subject Message-ID References])
    headers = original.payload&.headers || []
    reply_to = header(headers, 'Reply-To') || header(headers, 'From')
    subject = header(headers, 'Subject')
    subject = "Re: #{subject}" unless subject&.start_with?('Re:')
    message_id = header(headers, 'Message-ID')
    refs = [header(headers, 'References'), message_id].compact.join(' ')

    mail = build_mail(to: reply_to, subject: subject,
                      text: options[:text], html: options[:html],
                      in_reply_to: message_id, references: refs)

    create_draft(mail, thread_id: original.thread_id)
  end

  def draft_new(options)
    mail = build_mail(to: options[:to], subject: options[:subject],
                      text: options[:text], html: options[:html],
                      cc: options[:cc], bcc: options[:bcc])

    create_draft(mail)
  end

  def create_draft(mail, thread_id: nil)
    msg = Google::Apis::GmailV1::Message.new
    msg.thread_id = thread_id if thread_id
    draft_obj = Google::Apis::GmailV1::Draft.new(message: msg)

    result = @gmail.create_user_draft(
      'me', draft_obj,
      upload_source: StringIO.new(mail.to_s),
      content_type: 'message/rfc822'
    )

    success(
      draft_id: result.id,
      message_id: result.message&.id,
      thread: result.message&.thread_id
    )
  end
end

# ── CLI dispatch ──

def parse_options(*specs)
  options = {}
  parser = OptionParser.new do |opts|
    specs.each do |name, flag, type, repeatable|
      handler = if repeatable
                  lambda { |v| (options[name] ||= []) << v }
                else
                  lambda { |v| options[name] = v }
                end

      if type
        opts.on(flag, type, &handler)
      else
        opts.on(flag, &handler)
      end
    end
  end
  parser.parse!
  options
end

def check_help(usage_text)
  if ARGV.include?('--help') || ARGV.include?('-h')
    puts usage_text
    exit 0
  end
end

if $PROGRAM_NAME == __FILE__ # tests load this file without running the CLI
begin
  profile = GoogleClient.extract_profile!(ARGV)
  cli = GmailCLI.new(profile: profile)
  command = ARGV.shift

  case command
  when 'list', 'search'
    check_help(<<~HELP)
      Usage: google-cli emails list [options]
        List inbox messages (alias: search)
        --label LABEL        Filter by label (default: INBOX)
        --q QUERY            Gmail search query
        --limit N            Max results (default: 20)
        --page-token TOKEN   Pagination token
      Example: google-cli emails list --q "from:github" --limit 5
    HELP
    options = parse_options(
      [:label, '--label LABEL', nil],
      [:q, '--q QUERY', nil],
      [:limit, '--limit N', Integer],
      [:page_token, '--page-token TOKEN', nil]
    )
    cli.list(options)

  when 'starred'
    check_help(<<~HELP)
      Usage: google-cli emails starred [options]
        List starred messages
        --limit N            Max results (default: 20)
        --page-token TOKEN   Pagination token
    HELP
    options = parse_options(
      [:limit, '--limit N', Integer],
      [:page_token, '--page-token TOKEN', nil]
    )
    cli.starred(options)

  when 'get'
    check_help(<<~HELP)
      Usage: google-cli emails get --id MESSAGE_ID
        Get full message content
        --id ID    Message ID (required)
    HELP
    options = parse_options([:id, '--id ID', nil])
    cli.get(options)

  when 'headers'
    check_help(<<~HELP)
      Usage: google-cli emails headers --id MESSAGE_ID
        Print only these headers as JSON: Message-ID, In-Reply-To, References, From, To, Cc, Date,
        Authentication-Results, X-GXB-Task. Never a body, subject, snippet or file name.
        --id ID    Message ID (required)
    HELP
    options = parse_options([:id, '--id ID', nil])
    cli.headers(options)

  when 'thread'
    check_help(<<~HELP)
      Usage: google-cli emails thread --id THREAD_ID
        Get all messages in a thread
        --id ID    Thread ID (required)
    HELP
    options = parse_options([:id, '--id ID', nil])
    cli.thread(options)

  when 'attachment'
    check_help(<<~HELP)
      Usage: google-cli emails attachment --message-id ID --attachment-id ID [--output PATH]
        Download an email attachment
        --message-id ID      Message ID (required)
        --attachment-id ID   Attachment ID (required)
        --output PATH        Save to file path
    HELP
    options = parse_options(
      [:message_id, '--message-id ID', nil],
      [:attachment_id, '--attachment-id ID', nil],
      [:output, '--output PATH', nil]
    )
    cli.attachment(options)

  when 'send'
    check_help(<<~HELP)
      Usage: google-cli emails send --to ADDR --subject SUBJ [options]
        Send an email (always ends with "Sent from my agent" and a robot emoji)
        --to ADDR               Recipient (required)
        --subject SUBJ          Subject line (required)
        --text TEXT             Plain text body
        --html HTML             HTML body
        --cc CC                 CC recipients
        --bcc BCC               BCC recipients
        --attachment PATH       Attachment file path (repeatable)
        --file PATH             Alias for --attachment
        --task ID               Add the header X-GXB-Task: ID (task number; header only, no text change)
                                and, after the send, record it on the task (tasks-cli --profile email-recorder:gmail emails record; a failure is a warning, the send stands)
      Prints message_id (the RFC Message-ID, set by us and read back from the sent copy), id, thread.
      Example: google-cli emails send --to "bob@example.com" --subject "Hello" --text "Hi" --attachment ./notes.txt
    HELP
    options = parse_options(
      [:to, '--to ADDR', nil],
      [:subject, '--subject SUBJ', nil],
      [:text, '--text TEXT', nil],
      [:html, '--html HTML', nil],
      [:cc, '--cc CC', nil],
      [:bcc, '--bcc BCC', nil],
      [:attachments, '--attachment PATH', nil, true],
      [:attachments, '--file PATH', nil, true],
      [:task, '--task ID', nil]
    )
    cli.send_email(options)

  when 'reply'
    check_help(<<~HELP)
      Usage: google-cli emails reply --id MESSAGE_ID [options]
        Reply in the same thread (always ends with "Sent from my agent" and a robot emoji)
        Goes to the sender; for a message you sent yourself, to its original recipients.
        --id ID             Message ID to reply to (required)
        --text TEXT         Plain text body
        --html HTML         HTML body
        --cc CC             CC recipients (comma-separated; people already in To are skipped)
        --bcc BCC           BCC recipients (same rule)
        --attachment PATH   Attachment file path (repeatable)
        --file PATH         Alias for --attachment
        --task ID           Add the header X-GXB-Task: ID (task number; header only, no text change)
                            and, after the send, record it on the task (a failure is a warning, the send stands)
      Prints message_id (the RFC Message-ID, set by us and read back from the sent copy), id, thread.
    HELP
    options = parse_options(
      [:id, '--id ID', nil],
      [:text, '--text TEXT', nil],
      [:html, '--html HTML', nil],
      [:cc, '--cc CC', nil],
      [:bcc, '--bcc BCC', nil],
      [:attachments, '--attachment PATH', nil, true],
      [:attachments, '--file PATH', nil, true],
      [:task, '--task ID', nil]
    )
    cli.reply(options)

  when 'draft'
    check_help(<<~HELP)
      Usage: google-cli emails draft [options]
        Create a draft reply (--id) or new draft (--to --subject)
        --id ID          Message ID to reply to (for reply drafts)
        --to ADDR        Recipient (for new drafts)
        --subject SUBJ   Subject (for new drafts)
        --text TEXT       Plain text body
        --html HTML       HTML body
        --cc CC           CC recipients
        --bcc BCC         BCC recipients
    HELP
    options = parse_options(
      [:id, '--id ID', nil],
      [:to, '--to ADDR', nil],
      [:subject, '--subject SUBJ', nil],
      [:text, '--text TEXT', nil],
      [:html, '--html HTML', nil],
      [:cc, '--cc CC', nil],
      [:bcc, '--bcc BCC', nil]
    )
    cli.draft(options)

  when 'drafts'
    subcommand = ARGV.shift
    case subcommand
    when '--help', '-h'
      puts <<~HELP
        Usage: google-cli emails drafts <list|send> [options]
          Manage drafts
          Subcommands: list, send
      HELP
      exit 0
    when 'list'
      check_help(<<~HELP)
        Usage: google-cli emails drafts list [options]
          List drafts
          --limit N            Max results (default: 20)
          --page-token TOKEN   Pagination token
      HELP
      options = parse_options(
        [:limit, '--limit N', Integer],
        [:page_token, '--page-token TOKEN', nil]
      )
      cli.drafts_list(options)
    when 'send'
      check_help(<<~HELP)
        Usage: google-cli emails drafts send --id DRAFT_ID
          Send an existing draft
          --id ID    Draft ID (required)
      HELP
      options = parse_options([:id, '--id ID', nil])
      cli.drafts_send(options)
    else
      cli.error("Unknown drafts subcommand: #{subcommand}", 'USAGE', 'Subcommands: list, send')
    end

  when 'delete-draft'
    check_help(<<~HELP)
      Usage: google-cli emails delete-draft --id DRAFT_ID
        Delete a draft
        --id ID    Draft ID (required)
    HELP
    options = parse_options([:id, '--id ID', nil])
    cli.delete_draft(options)

  when 'star'
    check_help("Usage: google-cli emails star [--id MESSAGE_ID | --thread THREAD_ID]\n  Star a message or thread")
    options = parse_options([:id, '--id ID', nil], [:thread, '--thread ID', nil])
    cli.star(options)

  when 'unstar'
    check_help("Usage: google-cli emails unstar [--id MESSAGE_ID | --thread THREAD_ID]\n  Unstar a message or thread")
    options = parse_options([:id, '--id ID', nil], [:thread, '--thread ID', nil])
    cli.unstar(options)

  when 'read'
    check_help("Usage: google-cli emails read [--id MESSAGE_ID | --thread THREAD_ID]\n  Mark a message or thread as read")
    options = parse_options([:id, '--id ID', nil], [:thread, '--thread ID', nil])
    cli.mark_read(options)

  when 'unread'
    check_help("Usage: google-cli emails unread [--id MESSAGE_ID | --thread THREAD_ID]\n  Mark a message or thread as unread")
    options = parse_options([:id, '--id ID', nil], [:thread, '--thread ID', nil])
    cli.mark_unread(options)

  when 'archive'
    check_help("Usage: google-cli emails archive [--id MESSAGE_ID | --thread THREAD_ID]\n  Archive a message or thread (remove from INBOX)")
    options = parse_options([:id, '--id ID', nil], [:thread, '--thread ID', nil])
    cli.archive(options)

  when 'spam'
    check_help("Usage: google-cli emails spam [--id MESSAGE_ID | --thread THREAD_ID]\n  Mark a message or thread as spam")
    options = parse_options([:id, '--id ID', nil], [:thread, '--thread ID', nil])
    cli.spam(options)

  when 'trash'
    check_help("Usage: google-cli emails trash [--id MESSAGE_ID | --thread THREAD_ID]\n  Move a message or thread to trash")
    options = parse_options([:id, '--id ID', nil], [:thread, '--thread ID', nil])
    cli.trash(options)

  when 'labels'
    check_help(<<~HELP)
      Usage: google-cli emails labels [--list] [--create NAME]
        List or create labels
        --list       List all labels (default)
        --create NAME   Create a new label
    HELP
    options = parse_options(
      [:list, '--list', nil],
      [:create, '--create NAME', nil]
    )
    cli.labels(options)

  when '--help', '-h', 'help', nil
    puts <<~HELP
      google-cli emails - Gmail CLI

      Commands:
        list         List messages (--label, --q, --limit, --page-token)
        starred      List starred messages (--limit, --page-token)
        get          Get full message (--id)
        thread       Get all messages in a thread (--id)
        send         Send email (--to, --subject, --text, --html, --cc, --bcc, --attachment)
        reply        Reply in the thread (--id, --text, --html, --cc, --bcc, --attachment)
        draft        Create draft (--id for reply, or --to --subject for new)
        drafts       Manage drafts (list, send)
        delete-draft Delete a draft (--id)
        star         Star message (--id)
        unstar       Unstar message (--id)
        read         Mark as read (--id)
        unread       Mark as unread (--id)
        archive      Archive message (--id)
        spam         Mark message as spam (--id)
        trash        Trash message (--id)
        attachment   Download attachment (--message-id, --attachment-id, --output)
        labels       List/create labels (--list, --create)
        search       Alias for list --q

      Run: google-cli emails <command> --help for details
    HELP
    exit 0

  else
    cli.error("Unknown command: #{command}", 'USAGE',
              'Commands: list, starred, get, thread, send, reply, draft, drafts, ' \
              'delete-draft, star, unstar, read, unread, archive, spam, trash, attachment, labels, search')
  end
rescue Google::Apis::AuthorizationError => e
  puts JSON.generate(ok: false, error: 'Authentication failed', code: 'AUTH', details: e.message)
  exit 1
rescue Signet::AuthorizationError => e
  puts JSON.generate(ok: false, error: 'Authorization error', code: 'AUTH', details: e.message)
  exit 1
rescue StandardError => e
  puts JSON.generate(ok: false, error: e.message, code: 'ERROR', details: e.backtrace.first(3).join("\n"))
  exit 1
end
end
