#!/usr/bin/env ruby
# script/authorize.rb
#
# Purpose:
#   One-shot OAuth installed-app flow to mint a Google refresh token for
#   any Google account (e.g. christian@gxb.vc). Requests the union of all
#   scopes the toolkit uses so a single token works across Gmail, Calendar,
#   Drive, Tasks, People, Forms, and Analytics.
#
# Usage:
#   cd ~/tools/google-cli
#   bundle exec ruby script/authorize.rb [--profile NAME] [--port N]
#
# Examples:
#   bundle exec ruby script/authorize.rb --profile gxb
#   bundle exec ruby script/authorize.rb              # default (no profile suffix)
#
# Requires GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET in ~/tools/.env
# (must be a "Desktop app" OAuth client, or a Web client with
# http://localhost:<port>/ in its authorized redirect URIs).

require 'dotenv/load'
require 'json'
require 'net/http'
require 'optparse'
require 'securerandom'
require 'socket'
require 'uri'
require 'webrick'

require_relative '../lib/google_client'

options = { port: 8765, profile: nil }
OptionParser.new do |opts|
  opts.banner = 'Usage: bundle exec ruby script/authorize.rb [--profile NAME] [--port N]'
  opts.on('--profile NAME', 'Profile name (env var suffix will be _UPCASE)') { |v| options[:profile] = v }
  opts.on('--port N', Integer, 'Loopback port for the redirect (default: 8765)') { |v| options[:port] = v }
end.parse!

client_id     = ENV['GOOGLE_CLIENT_ID']
client_secret = ENV['GOOGLE_CLIENT_SECRET']

abort 'GOOGLE_CLIENT_ID missing in env' unless client_id && !client_id.empty?
abort 'GOOGLE_CLIENT_SECRET missing in env' unless client_secret && !client_secret.empty?

redirect_uri = "http://localhost:#{options[:port]}/"
state = SecureRandom.hex(16)

auth_params = {
  client_id: client_id,
  redirect_uri: redirect_uri,
  response_type: 'code',
  scope: GoogleClient::ALL_SCOPES.join(' '),
  access_type: 'offline',
  prompt: 'consent', # force refresh_token issuance even if previously granted
  state: state,
}
auth_url = "https://accounts.google.com/o/oauth2/v2/auth?#{URI.encode_www_form(auth_params)}"

warn "Opening browser for consent..."
warn "If it doesn't open, visit:\n  #{auth_url}\n"
system('open', auth_url) || warn("(couldn't `open` — paste the URL manually)")

# Spin up a one-shot webrick server to catch the redirect.
captured = {}
server = WEBrick::HTTPServer.new(
  Port: options[:port],
  BindAddress: '127.0.0.1',
  Logger: WEBrick::Log.new(File::NULL),
  AccessLog: []
)

server.mount_proc '/' do |req, res|
  code  = req.query['code']
  err   = req.query['error']

  # Ignore favicon / preflight / random hits that have neither code nor error.
  unless code || err
    res.status = 204
    next
  end

  captured[:code]  = code
  captured[:state] = req.query['state']
  captured[:error] = err

  res['Content-Type'] = 'text/html; charset=utf-8'
  if err
    res.body = "<h1>Auth error: #{err}</h1><p>Check the terminal.</p>"
  else
    res.body = "<h1>Got it.</h1><p>You can close this tab and return to the terminal.</p>"
  end

  Thread.new { sleep 0.2; server.shutdown }
end

trap('INT') { server.shutdown }
server.start

if captured[:error]
  abort "OAuth error: #{captured[:error]}"
end

abort 'No authorization code received' unless captured[:code]

if captured[:state] != state
  abort "State mismatch (expected #{state}, got #{captured[:state]})"
end

# Exchange authorization code for tokens.
token_uri = URI('https://oauth2.googleapis.com/token')
res = Net::HTTP.post_form(token_uri,
  code: captured[:code],
  client_id: client_id,
  client_secret: client_secret,
  redirect_uri: redirect_uri,
  grant_type: 'authorization_code'
)

unless res.is_a?(Net::HTTPSuccess)
  warn "Token exchange failed (HTTP #{res.code}):"
  warn res.body
  exit 1
end

body = JSON.parse(res.body)
refresh_token = body['refresh_token']

unless refresh_token
  warn 'No refresh_token in response. Google only issues one on first consent;'
  warn 'visit https://myaccount.google.com/permissions, revoke this app, then re-run.'
  warn "Full response:\n#{body.inspect}"
  exit 1
end

env_var = if options[:profile]
            "GOOGLE_REFRESH_TOKEN_#{options[:profile].upcase}"
          else
            'GOOGLE_REFRESH_TOKEN'
          end

puts
puts '─' * 60
puts "Refresh token (paste into ~/tools/.env):"
puts
puts "#{env_var}=#{refresh_token}"
puts '─' * 60
puts
puts "After saving, verify with:"
if options[:profile]
  puts "  google-cli --profile #{options[:profile]} drive drives"
else
  puts "  google-cli drive drives"
end
