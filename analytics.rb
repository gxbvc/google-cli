#!/usr/bin/env ruby
# tools/google/analytics.rb
#
# Purpose:
#   Google Analytics Data API (GA4) CLI. Outputs compact JSON for LLM parsing.
#
# Usage:
#   google-cli analytics <command> [options]
#
# Commands:
#   metadata    - List available dimensions and metrics for a property
#   report      - Run a custom report with flexible metrics/dimensions/date-range
#   realtime    - Run a realtime report
#   overview    - Sessions, users, pageviews, bounce rate over N days
#   pages       - Top pages by sessions
#   sources     - Traffic sources breakdown
#   conversions - Conversion events summary
#   ads         - Google Ads traffic (campaigns, clicks, sessions)
#
# Environment:
#   - GA4_PROPERTY_ID (required): GA4 property ID (just the number, e.g., 5262200068)
#   - GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, GOOGLE_REFRESH_TOKEN (OAuth)
#   - Or GOOGLE_SERVICE_ACCOUNT_JSON / GOOGLE_CREDENTIALS_JSON
#
# Notes:
#   - Outputs single-line JSON to stdout, logs to stderr
#   - Date ranges support relative (7daysAgo, yesterday, today) and absolute (2026-03-01) formats

require 'json'
require 'optparse'
require 'time'
require_relative 'lib/google_client'

def success(data)
  puts JSON.generate(ok: true, data: data)
  exit 0
end

def error(msg, code = 'ERROR', details = nil)
  puts JSON.generate(ok: false, error: msg, code: code, details: details)
  exit 1
end

def property_name(property_id)
  id = property_id.to_s.sub(/^properties\//, '')
  "properties/#{id}"
end

def get_property_id(options)
  id = options[:property] || ENV['GA4_PROPERTY_ID']
  error('Missing GA4 property ID. Set GA4_PROPERTY_ID env var or use --property ID', 'USAGE') unless id
  id
end

def check_help(usage_text)
  if ARGV.include?('--help') || ARGV.include?('-h')
    puts usage_text
    exit 0
  end
end

def parse_report_response(response)
  dim_headers = (response.dimension_headers || []).map(&:name)
  met_headers = (response.metric_headers || []).map(&:name)

  rows = (response.rows || []).map do |row|
    record = {}
    (row.dimension_values || []).each_with_index do |dv, i|
      record[dim_headers[i]] = dv.value
    end
    (row.metric_values || []).each_with_index do |mv, i|
      # Try to convert to number
      val = mv.value
      record[met_headers[i]] = val =~ /\A\d+\z/ ? val.to_i : (val =~ /\A[\d.]+\z/ ? val.to_f : val)
    end
    record
  end

  totals = nil
  if response.totals && !response.totals.empty?
    totals = {}
    response.totals.first.metric_values&.each_with_index do |mv, i|
      val = mv.value
      totals[met_headers[i]] = val =~ /\A\d+\z/ ? val.to_i : (val =~ /\A[\d.]+\z/ ? val.to_f : val)
    end
  end

  result = { rows: rows, row_count: response.row_count || rows.length }
  result[:totals] = totals if totals
  result
end

def build_dimensions(dimension_str)
  return [] unless dimension_str
  dimension_str.split(',').map do |d|
    Google::Apis::AnalyticsdataV1beta::Dimension.new(name: d.strip)
  end
end

def build_metrics(metric_str)
  return [] unless metric_str
  metric_str.split(',').map do |m|
    Google::Apis::AnalyticsdataV1beta::Metric.new(name: m.strip)
  end
end

def build_date_range(start_date, end_date)
  [Google::Apis::AnalyticsdataV1beta::DateRange.new(
    start_date: start_date,
    end_date: end_date
  )]
end

def build_order_bys(order_str, desc: true)
  return nil unless order_str
  order_str.split(',').map do |field|
    field = field.strip
    ob = Google::Apis::AnalyticsdataV1beta::OrderBy.new(desc: desc)
    # If it looks like a metric (contains uppercase or common metric names), use metric sort
    ob.metric = Google::Apis::AnalyticsdataV1beta::MetricOrderBy.new(metric_name: field)
    ob
  end
end

def build_filter(dimension, values)
  return nil unless dimension && values
  filter_values = values.split(',').map(&:strip)
  Google::Apis::AnalyticsdataV1beta::FilterExpression.new(
    filter: Google::Apis::AnalyticsdataV1beta::Filter.new(
      field_name: dimension,
      in_list_filter: Google::Apis::AnalyticsdataV1beta::InListFilter.new(values: filter_values)
    )
  )
end

def days_ago(n)
  "#{n}daysAgo"
end

begin
  profile = GoogleClient.extract_profile!(ARGV)
  analytics = GoogleClient.analytics_data_service(profile: profile)
  command = ARGV.shift
  options = {}

  case command
  when 'metadata'
    check_help(<<~HELP)
      Usage: google-cli analytics metadata [--property ID]
        List available dimensions and metrics for a GA4 property
        --property ID    GA4 property ID (default: GA4_PROPERTY_ID env var)
        --filter TEXT    Filter dimension/metric names containing TEXT
    HELP
    OptionParser.new do |opts|
      opts.on('--property ID') { |v| options[:property] = v }
      opts.on('--filter TEXT') { |v| options[:filter] = v }
    end.parse!

    prop = get_property_id(options)
    result = analytics.get_property_metadata("#{property_name(prop)}/metadata")

    dims = (result.dimensions || []).map { |d| { api_name: d.api_name, display_name: d.ui_name, description: d.description, category: d.category } }
    mets = (result.metrics || []).map { |m| { api_name: m.api_name, display_name: m.ui_name, description: m.description, category: m.category, type: m.type } }

    if options[:filter]
      f = options[:filter].downcase
      dims = dims.select { |d| d[:api_name].downcase.include?(f) || d[:display_name].to_s.downcase.include?(f) }
      mets = mets.select { |m| m[:api_name].downcase.include?(f) || m[:display_name].to_s.downcase.include?(f) }
    end

    success(dimensions: dims, metrics: mets, dimension_count: dims.length, metric_count: mets.length)

  when 'report'
    check_help(<<~HELP)
      Usage: google-cli analytics report --metrics METRICS [options]
        Run a custom GA4 report
        --metrics METRICS        Comma-separated metrics (required). e.g., sessions,users,screenPageViews
        --dimensions DIMS        Comma-separated dimensions. e.g., date,pagePath
        --start DATE             Start date (default: 7daysAgo). Accepts: NdaysAgo, yesterday, today, YYYY-MM-DD
        --end DATE               End date (default: today)
        --limit N                Max rows (default: 100)
        --order-by METRIC        Sort by metric (descending)
        --filter-dim DIMENSION   Dimension to filter on
        --filter-values VALUES   Comma-separated values for the filter dimension
        --property ID            GA4 property ID (default: GA4_PROPERTY_ID env var)
    HELP
    OptionParser.new do |opts|
      opts.on('--metrics METRICS') { |v| options[:metrics] = v }
      opts.on('--dimensions DIMS') { |v| options[:dimensions] = v }
      opts.on('--start DATE') { |v| options[:start] = v }
      opts.on('--end DATE') { |v| options[:end] = v }
      opts.on('--limit N', Integer) { |v| options[:limit] = v }
      opts.on('--order-by METRIC') { |v| options[:order_by] = v }
      opts.on('--filter-dim DIM') { |v| options[:filter_dim] = v }
      opts.on('--filter-values VALS') { |v| options[:filter_values] = v }
      opts.on('--property ID') { |v| options[:property] = v }
    end.parse!

    error('Missing --metrics', 'USAGE') unless options[:metrics]
    prop = get_property_id(options)

    request = Google::Apis::AnalyticsdataV1beta::RunReportRequest.new(
      date_ranges: build_date_range(options[:start] || '7daysAgo', options[:end] || 'today'),
      metrics: build_metrics(options[:metrics]),
      limit: options[:limit] || 100
    )

    dims = build_dimensions(options[:dimensions])
    request.dimensions = dims unless dims.empty?
    request.order_bys = build_order_bys(options[:order_by]) if options[:order_by]
    request.dimension_filter = build_filter(options[:filter_dim], options[:filter_values]) if options[:filter_dim]
    request.metric_aggregations = ['TOTAL']

    response = analytics.run_property_report(property_name(prop), request)
    success(parse_report_response(response))

  when 'realtime'
    check_help(<<~HELP)
      Usage: google-cli analytics realtime [options]
        Run a realtime report (last 30 minutes)
        --metrics METRICS        Comma-separated metrics (default: activeUsers)
        --dimensions DIMS        Comma-separated dimensions. e.g., country,city,unifiedScreenName
        --limit N                Max rows (default: 100)
        --property ID            GA4 property ID (default: GA4_PROPERTY_ID env var)
    HELP
    OptionParser.new do |opts|
      opts.on('--metrics METRICS') { |v| options[:metrics] = v }
      opts.on('--dimensions DIMS') { |v| options[:dimensions] = v }
      opts.on('--limit N', Integer) { |v| options[:limit] = v }
      opts.on('--property ID') { |v| options[:property] = v }
    end.parse!

    prop = get_property_id(options)

    request = Google::Apis::AnalyticsdataV1beta::RunRealtimeReportRequest.new(
      metrics: build_metrics(options[:metrics] || 'activeUsers'),
      limit: options[:limit] || 100
    )

    dims = build_dimensions(options[:dimensions])
    request.dimensions = dims unless dims.empty?

    response = analytics.run_property_realtime_report(property_name(prop), request)

    # Realtime response has same structure but no date ranges
    dim_headers = (response.dimension_headers || []).map(&:name)
    met_headers = (response.metric_headers || []).map(&:name)

    rows = (response.rows || []).map do |row|
      record = {}
      (row.dimension_values || []).each_with_index do |dv, i|
        record[dim_headers[i]] = dv.value
      end
      (row.metric_values || []).each_with_index do |mv, i|
        val = mv.value
        record[met_headers[i]] = val =~ /\A\d+\z/ ? val.to_i : (val =~ /\A[\d.]+\z/ ? val.to_f : val)
      end
      record
    end

    totals = nil
    if response.totals && !response.totals.empty?
      totals = {}
      response.totals.first.metric_values&.each_with_index do |mv, i|
        val = mv.value
        totals[met_headers[i]] = val =~ /\A\d+\z/ ? val.to_i : (val =~ /\A[\d.]+\z/ ? val.to_f : val)
      end
    end

    result = { rows: rows, row_count: response.row_count || rows.length }
    result[:totals] = totals if totals
    success(result)

  when 'overview'
    check_help(<<~HELP)
      Usage: google-cli analytics overview [options]
        Traffic overview: sessions, users, pageviews, bounce rate, avg session duration
        --days N           Number of days (default: 7)
        --property ID      GA4 property ID (default: GA4_PROPERTY_ID env var)
    HELP
    OptionParser.new do |opts|
      opts.on('--days N', Integer) { |v| options[:days] = v }
      opts.on('--property ID') { |v| options[:property] = v }
    end.parse!

    prop = get_property_id(options)
    days = options[:days] || 7

    request = Google::Apis::AnalyticsdataV1beta::RunReportRequest.new(
      date_ranges: build_date_range(days_ago(days), 'today'),
      metrics: build_metrics('sessions,totalUsers,newUsers,screenPageViews,bounceRate,averageSessionDuration,engagedSessions'),
      dimensions: build_dimensions('date'),
      order_bys: [Google::Apis::AnalyticsdataV1beta::OrderBy.new(
        dimension: Google::Apis::AnalyticsdataV1beta::DimensionOrderBy.new(dimension_name: 'date', order_type: 'ALPHANUMERIC'),
        desc: false
      )],
      metric_aggregations: ['TOTAL'],
      limit: days + 1
    )

    response = analytics.run_property_report(property_name(prop), request)
    success(parse_report_response(response))

  when 'pages'
    check_help(<<~HELP)
      Usage: google-cli analytics pages [options]
        Top pages by sessions
        --days N           Number of days (default: 7)
        --limit N          Max rows (default: 20)
        --property ID      GA4 property ID (default: GA4_PROPERTY_ID env var)
    HELP
    OptionParser.new do |opts|
      opts.on('--days N', Integer) { |v| options[:days] = v }
      opts.on('--limit N', Integer) { |v| options[:limit] = v }
      opts.on('--property ID') { |v| options[:property] = v }
    end.parse!

    prop = get_property_id(options)
    days = options[:days] || 7
    limit = options[:limit] || 20

    request = Google::Apis::AnalyticsdataV1beta::RunReportRequest.new(
      date_ranges: build_date_range(days_ago(days), 'today'),
      metrics: build_metrics('sessions,screenPageViews,totalUsers,bounceRate,averageSessionDuration'),
      dimensions: build_dimensions('pagePath,pageTitle'),
      order_bys: build_order_bys('sessions'),
      metric_aggregations: ['TOTAL'],
      limit: limit
    )

    response = analytics.run_property_report(property_name(prop), request)
    success(parse_report_response(response))

  when 'sources'
    check_help(<<~HELP)
      Usage: google-cli analytics sources [options]
        Traffic sources breakdown
        --days N           Number of days (default: 7)
        --limit N          Max rows (default: 20)
        --property ID      GA4 property ID (default: GA4_PROPERTY_ID env var)
    HELP
    OptionParser.new do |opts|
      opts.on('--days N', Integer) { |v| options[:days] = v }
      opts.on('--limit N', Integer) { |v| options[:limit] = v }
      opts.on('--property ID') { |v| options[:property] = v }
    end.parse!

    prop = get_property_id(options)
    days = options[:days] || 7
    limit = options[:limit] || 20

    request = Google::Apis::AnalyticsdataV1beta::RunReportRequest.new(
      date_ranges: build_date_range(days_ago(days), 'today'),
      metrics: build_metrics('sessions,totalUsers,newUsers,engagedSessions,bounceRate'),
      dimensions: build_dimensions('sessionDefaultChannelGroup,sessionSource,sessionMedium'),
      order_bys: build_order_bys('sessions'),
      metric_aggregations: ['TOTAL'],
      limit: limit
    )

    response = analytics.run_property_report(property_name(prop), request)
    success(parse_report_response(response))

  when 'conversions'
    check_help(<<~HELP)
      Usage: google-cli analytics conversions [options]
        Conversion events summary
        --days N           Number of days (default: 7)
        --limit N          Max rows (default: 20)
        --property ID      GA4 property ID (default: GA4_PROPERTY_ID env var)
    HELP
    OptionParser.new do |opts|
      opts.on('--days N', Integer) { |v| options[:days] = v }
      opts.on('--limit N', Integer) { |v| options[:limit] = v }
      opts.on('--property ID') { |v| options[:property] = v }
    end.parse!

    prop = get_property_id(options)
    days = options[:days] || 7
    limit = options[:limit] || 20

    request = Google::Apis::AnalyticsdataV1beta::RunReportRequest.new(
      date_ranges: build_date_range(days_ago(days), 'today'),
      metrics: build_metrics('eventCount,totalUsers,eventCountPerUser'),
      dimensions: build_dimensions('eventName,isConversionEvent'),
      order_bys: build_order_bys('eventCount'),
      dimension_filter: build_filter('isConversionEvent', 'true'),
      metric_aggregations: ['TOTAL'],
      limit: limit
    )

    response = analytics.run_property_report(property_name(prop), request)
    success(parse_report_response(response))

  when 'ads'
    check_help(<<~HELP)
      Usage: google-cli analytics ads [options]
        Google Ads traffic: campaigns, clicks, sessions
        --days N           Number of days (default: 7)
        --limit N          Max rows (default: 20)
        --property ID      GA4 property ID (default: GA4_PROPERTY_ID env var)
    HELP
    OptionParser.new do |opts|
      opts.on('--days N', Integer) { |v| options[:days] = v }
      opts.on('--limit N', Integer) { |v| options[:limit] = v }
      opts.on('--property ID') { |v| options[:property] = v }
    end.parse!

    prop = get_property_id(options)
    days = options[:days] || 7
    limit = options[:limit] || 20

    request = Google::Apis::AnalyticsdataV1beta::RunReportRequest.new(
      date_ranges: build_date_range(days_ago(days), 'today'),
      metrics: build_metrics('sessions,totalUsers,newUsers,engagedSessions,bounceRate,conversions'),
      dimensions: build_dimensions('sessionCampaignName,sessionGoogleAdsAdGroupName'),
      order_bys: build_order_bys('sessions'),
      dimension_filter: build_filter('sessionDefaultChannelGroup', 'Paid Search,Paid Social,Paid Video,Paid Shopping,Display,Cross-network'),
      metric_aggregations: ['TOTAL'],
      limit: limit
    )

    response = analytics.run_property_report(property_name(prop), request)
    success(parse_report_response(response))

  when '--help', '-h', 'help', nil
    puts <<~HELP
      google-cli analytics - Google Analytics Data API (GA4) CLI

      Commands:
        metadata      List available dimensions and metrics (--property, --filter)
        report        Run a custom report (--metrics, --dimensions, --start, --end, --limit, --order-by)
        realtime      Realtime report (--metrics, --dimensions, --limit)
        overview      Traffic overview by day (--days, --property)
        pages         Top pages by sessions (--days, --limit, --property)
        sources       Traffic sources breakdown (--days, --limit, --property)
        conversions   Conversion events summary (--days, --limit, --property)
        ads           Google Ads traffic (--days, --limit, --property)

      All commands accept --property ID (or set GA4_PROPERTY_ID env var).

      Run: google-cli analytics <command> --help for details
    HELP
    exit 0

  else
    error("Unknown command: #{command}", 'USAGE',
      'Commands: metadata, report, realtime, overview, pages, sources, conversions, ads')
  end

rescue Google::Apis::AuthorizationError => e
  error('Authentication failed. You may need to re-authorize with analytics.readonly scope.', 'AUTH', e.message)
rescue Signet::AuthorizationError => e
  error('Authorization error. You may need to re-authorize with analytics.readonly scope.', 'AUTH', e.message)
rescue Google::Apis::ClientError => e
  error(e.message, 'CLIENT_ERROR', e.body)
rescue => e
  error(e.message, 'ERROR', e.backtrace.first(3).join("\n"))
end
