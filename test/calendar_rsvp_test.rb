require 'minitest/autorun'
require 'json'
require 'stringio'

require_relative '../calendar'

class RsvpFakeCalendar
  attr_reader :patches

  def initialize(attendees)
    @attendees = attendees
    @patches = []
  end

  def get_event(_cal, id)
    Google::Apis::CalendarV3::Event.new(id: id, summary: 'Party', attendees: @attendees,
                                        start: Google::Apis::CalendarV3::EventDateTime.new(date_time: '2026-12-12T18:00:00-06:00'),
                                        end: Google::Apis::CalendarV3::EventDateTime.new(date_time: '2026-12-12T21:00:00-06:00'))
  end

  def patch_event(cal, id, event, **opts)
    @patches << [cal, id, event, opts]
    get_event(cal, id).tap { |e| e.attendees = event.attendees }
  end
end

class CalendarRsvpTest < Minitest::Test
  A = Google::Apis::CalendarV3::EventAttendee

  def run_rsvp(attendees, options)
    cal = RsvpFakeCalendar.new(attendees)
    cli = CalendarCLI.allocate
    cli.instance_variable_set(:@calendar, cal)
    out = StringIO.new
    $stdout = out
    begin
      cli.rsvp(options)
    rescue SystemExit
      nil
    ensure
      $stdout = STDOUT
    end
    [cal, JSON.parse(out.string.lines.last)]
  end

  def people
    [A.new(email: 'me@gmail.com', self: true, response_status: 'needsAction'),
     A.new(email: 'sarah@gmail.com', response_status: 'accepted')]
  end

  def test_accept_changes_only_own_response_and_notifies
    cal, out = run_rsvp(people, id: 'E1', response: 'accepted')
    assert out['ok']
    _cal, id, event, opts = cal.patches.first
    assert_equal 'E1', id
    assert_equal({ send_updates: 'all' }, opts)
    assert_equal %w[accepted accepted], event.attendees.map(&:response_status)
    assert_equal %w[me@gmail.com sarah@gmail.com], event.attendees.map(&:email)
    assert_nil event.summary
  end

  def test_bad_response_refused
    cal, out = run_rsvp(people, id: 'E1', response: 'maybe')
    refute out['ok']
    assert_empty cal.patches
  end

  def test_not_an_attendee_refused
    cal, out = run_rsvp([A.new(email: 'x@y.z', response_status: 'accepted')], id: 'E1', response: 'declined')
    refute out['ok']
    assert_empty cal.patches
  end
end
