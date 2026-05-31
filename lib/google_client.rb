require 'dotenv/load'
require 'googleauth'
require 'google/apis/gmail_v1'
require 'google/apis/calendar_v3'
require 'google/apis/tasks_v1'
require 'google/apis/drive_v3'
require 'google/apis/people_v1'
require 'google/apis/forms_v1'
require 'google/apis/analyticsdata_v1beta'
require 'stringio'

module GoogleClient
  GMAIL_SCOPES = [
    'https://www.googleapis.com/auth/gmail.modify',
    'https://www.googleapis.com/auth/gmail.send'
  ].freeze

  CALENDAR_SCOPES = [
    'https://www.googleapis.com/auth/calendar'
  ].freeze

  TASKS_SCOPES = [
    'https://www.googleapis.com/auth/tasks'
  ].freeze

  DRIVE_SCOPES = [
    'https://www.googleapis.com/auth/drive'
  ].freeze

  PEOPLE_SCOPES = [
    'https://www.googleapis.com/auth/contacts.readonly'
  ].freeze

  FORMS_SCOPES = [
    'https://www.googleapis.com/auth/forms.body'
  ].freeze

  ANALYTICS_SCOPES = [
    'https://www.googleapis.com/auth/analytics.readonly'
  ].freeze

  ALL_SCOPES = (
    GMAIL_SCOPES + CALENDAR_SCOPES + TASKS_SCOPES + DRIVE_SCOPES +
    PEOPLE_SCOPES + FORMS_SCOPES + ANALYTICS_SCOPES
  ).uniq.freeze

  def self.gmail_service(profile: nil)
    service = Google::Apis::GmailV1::GmailService.new
    service.authorization = credentials(GMAIL_SCOPES, profile: profile)
    service
  end

  def self.calendar_service(profile: nil)
    service = Google::Apis::CalendarV3::CalendarService.new
    service.authorization = credentials(CALENDAR_SCOPES, profile: profile)
    service
  end

  def self.tasks_service(profile: nil)
    service = Google::Apis::TasksV1::TasksService.new
    service.authorization = credentials(TASKS_SCOPES, profile: profile)
    service
  end

  def self.drive_service(profile: nil)
    service = Google::Apis::DriveV3::DriveService.new
    service.authorization = credentials(DRIVE_SCOPES, profile: profile)
    service
  end

  def self.people_service(profile: nil)
    service = Google::Apis::PeopleV1::PeopleServiceService.new
    service.authorization = credentials(PEOPLE_SCOPES, profile: profile)
    service
  end

  def self.forms_service(profile: nil)
    service = Google::Apis::FormsV1::FormsService.new
    service.authorization = credentials(FORMS_SCOPES, profile: profile)
    service
  end

  def self.analytics_data_service(profile: nil)
    service = Google::Apis::AnalyticsdataV1beta::AnalyticsDataService.new
    service.authorization = credentials(ANALYTICS_SCOPES, profile: profile)
    service
  end

  # Removes `--profile NAME` (or `--profile=NAME`) from argv and returns the value,
  # or nil if not present. Call before OptionParser sees argv so every subcommand
  # can accept the flag without declaring it explicitly.
  def self.extract_profile!(argv = ARGV)
    i = argv.index('--profile')
    if i && argv[i + 1]
      val = argv[i + 1]
      argv.slice!(i, 2)
      return val
    end

    i = argv.index { |a| a.is_a?(String) && a.start_with?('--profile=') }
    if i
      val = argv[i].split('=', 2)[1]
      argv.slice!(i)
      return val
    end

    nil
  end

  def self.credentials(scopes, profile: nil)
    profile ||= ENV['GOOGLE_PROFILE']
    profile = nil if profile && profile.empty?
    suffix = profile ? "_#{profile.upcase}" : ''

    client_id     = ENV['GOOGLE_CLIENT_ID']     || ENV['CLIENT_ID']
    client_secret = ENV['GOOGLE_CLIENT_SECRET'] || ENV['CLIENT_SECRET']
    refresh_token = ENV["GOOGLE_REFRESH_TOKEN#{suffix}"]
    refresh_token ||= ENV['REFRESH_TOKEN'] if suffix.empty?
    sa_json       = ENV['GOOGLE_SERVICE_ACCOUNT_JSON'] || ENV['SERVICE_ACCOUNT_JSON']
    oauth_json    = ENV['GOOGLE_CREDENTIALS_JSON']     || ENV['CREDENTIALS_JSON']

    if profile && refresh_token.nil? && sa_json.nil? && oauth_json.nil?
      raise "No refresh token for profile '#{profile}'. " \
            "Set GOOGLE_REFRESH_TOKEN#{suffix} in ~/tools/.env " \
            "(run `bundle exec ruby script/authorize.rb --profile #{profile}` to mint one)."
    end

    if sa_json
      Google::Auth::ServiceAccountCredentials.make_creds(
        json_key_io: StringIO.new(sa_json),
        scope: scopes
      )
    elsif oauth_json
      Google::Auth::UserRefreshCredentials.make_creds(
        json_key_io: StringIO.new(oauth_json),
        scope: scopes
      )
    elsif client_id && client_secret && refresh_token
      Google::Auth::UserRefreshCredentials.new(
        client_id: client_id,
        client_secret: client_secret,
        refresh_token: refresh_token,
        scope: scopes
      )
    else
      raise 'No valid Google credentials found in env'
    end
  end
end
