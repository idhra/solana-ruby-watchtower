# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'

module Solana::Ruby::Watchtower
  # The software versions the Solana Foundation Delegation Program requires,
  # epoch by epoch, from its public API:
  #
  #   GET https://api.solana.org/api/community/v1/sfdp_required_versions?cluster=mainnet
  #   {"data": [{"epoch": 1118, "agave_min_version": "4.5.0", "agave_max_version": null,
  #              "firedancer_min_version": "client not allowed", "firedancer_max_version": null,
  #              "firedancer_full_min_version": "26.11.2", "firedancer_full_max_version": null, ...}, ...]}
  #
  # The list covers the current epoch and the next few, so a raised minimum is
  # known before it applies.
  class Sfdp
    class Error < Solana::Ruby::Watchtower::Error; end

    # One epoch's limits. Each client maps to [min, max]; nil is no limit, and a
    # min that is not a version (the API says "client not allowed") bars the client.
    Requirement = Data.define(:epoch, :limits)

    # The API's field prefix for each client.
    CLIENT_FIELDS = { 'agave' => 'agave', 'frankendancer' => 'firedancer', 'firedancer' => 'firedancer_full' }.freeze

    def initialize(url, timeout: 10)
      @url     = url
      @timeout = timeout
    end

    def host = URI.parse(@url).host

    # The requirements for cluster ('mainnet' or 'testnet'), sorted by epoch, as
    # plain hashes (see .parse), so they can be cached in a CheckState.
    def fetch(cluster)
      uri = URI.parse(@url)
      uri.query = URI.encode_www_form(cluster: cluster)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 5, read_timeout: @timeout) do |http|
        http.get(uri.request_uri, 'Accept' => 'application/json')
      end
      raise Error, "#{uri.host} answered HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      rows = JSON.parse(response.body.to_s)['data']
      raise Error, "#{uri.host} listed no epochs for #{cluster}" unless rows.is_a?(Array) && rows.any?

      rows.map { |row| row.slice('epoch', *CLIENT_FIELDS.values.flat_map { |f| ["#{f}_min_version", "#{f}_max_version"] }) }
          .sort_by { |row| Integer(row['epoch']) }
    rescue JSON::ParserError
      raise Error, "#{uri.host} did not answer with JSON"
    rescue Error
      raise
    rescue StandardError => e
      raise Error, "#{uri.host}: #{e.class}"
    end

    def self.requirement(row)
      Requirement.new(epoch: Integer(row['epoch']),
                      limits: CLIENT_FIELDS.transform_values { |f| [row["#{f}_min_version"], row["#{f}_max_version"]] })
    end

    # The client a gossip version string belongs to. The clients number their
    # releases far apart: Agave 1.x to 9.x (Jito, BAM and other Agave forks
    # included), Frankendancer 0.x, Firedancer 26.x and later (year.month).
    def self.client(version)
      major = version.to_s[/\A\d+/]
      return nil unless major

      case Integer(major, 10)
      when 0       then 'frankendancer'
      when 1..25   then 'agave'
      else              'firedancer'
      end
    end

    # Why version does not meet the requirement, or nil when it does.
    def self.problem(version, requirement)
      client = client(version)
      return "version #{version.inspect} is not one SFDP recognises" unless client

      min, max = requirement.limits.fetch(client)
      return "#{client} #{version}: #{min}" if min && !version?(min)

      running = Gem::Version.new(version)
      if min && running < Gem::Version.new(min)
        "#{client} #{version} is below the minimum #{min}"
      elsif max && version?(max) && running > Gem::Version.new(max)
        "#{client} #{version} is above the maximum #{max}"
      end
    rescue ArgumentError
      "version #{version.inspect} cannot be compared"
    end

    def self.version?(text) = text.to_s.match?(/\A\d+(\.\d+)*/) && Gem::Version.correct?(text.to_s)
  end
end
