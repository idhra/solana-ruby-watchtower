# frozen_string_literal: true

require 'erb'
require 'yaml'

module Solana::Ruby::Watchtower
  class ConfigError < Error; end

  # The settings for one validator, from a hash or a YAML file.
  #
  # A file is passed through ERB first, so secrets can stay in the environment:
  #
  #   bot_token: <%= ENV['TELEGRAM_BOT_TOKEN'] %>
  #
  # Everything is checked when the config is built, so a typo stops the monitor
  # at startup rather than leaving it running blind.
  class Config
    Node = Data.define(:name, :ip, :unstaked_identity)

    # A balance to watch: account is 'identity' or 'vote_account', levels maps
    # each configured level to the lamports it starts below.
    BalanceRule = Data.define(:account, :levels)

    # Most severe first. A balance or version takes the first level it meets.
    LEVELS = %w[critical danger warning].freeze
    BALANCE_ACCOUNTS = %w[identity vote_account].freeze
    SFDP_CLUSTERS = %w[mainnet testnet].freeze
    LAMPORTS_PER_SOL = 1_000_000_000

    DEFAULTS = {
      'rpc_urls'                     => ['https://api.mainnet-beta.solana.com'],
      'rpc_timeout_seconds'          => 10,
      # Last vote this many slots behind the tip counts as not voting. Healthy
      # lag is a handful of slots; the cluster's delinquency mark is 128.
      'max_vote_lag_slots'           => 100,
      # Consecutive bad vote checks before an alert fires.
      'failures_to_alert'            => 2,
      # All RPC endpoints failing, held back longer: public RPC rate-limits in bursts.
      'rpc_failures_to_alert'        => 4,
      'realert_minutes'              => 30,
      # The staked identity's gossip address changing this many times within the
      # window means two nodes are advertising it.
      'double_active_moves'          => 2,
      'double_active_window_minutes' => 15,
      'votes_interval_seconds'       => 30,
      # getClusterNodes returns the whole cluster (well over a megabyte), so the
      # gossip checks run less often than the vote check.
      'gossip_interval_seconds'      => 120,
      'balances_interval_seconds'    => 300,
      # The SFDP requirements change once an epoch at most, so the versions
      # check runs every 10 minutes and refetches them hourly.
      'versions_interval_seconds'    => 600,
      'sfdp_refresh_minutes'         => 60,
      'sfdp_url'                     => 'https://api.solana.org/api/community/v1/sfdp_required_versions',
      # How often a leveled alert (balances, versions) repeats while it stays at
      # its level. A move to another level is always sent at once.
      'level_realert_minutes'        => { 'critical' => 30, 'danger' => 120, 'warning' => 1440 },
      'state_file'                   => 'watchtower-state.json',
      'notify'                       => {}
    }.freeze

    POSITIVE_INTEGERS = %w[
      rpc_timeout_seconds max_vote_lag_slots failures_to_alert rpc_failures_to_alert realert_minutes
      double_active_moves double_active_window_minutes votes_interval_seconds gossip_interval_seconds
      balances_interval_seconds versions_interval_seconds sfdp_refresh_minutes
    ].freeze

    PUBKEY = /\A[1-9A-HJ-NP-Za-km-z]{32,44}\z/

    attr_reader :name, :vote_account, :identity, :nodes, :rpc_urls, :notify, :heartbeat_url, :state_file,
                :state_prefix, :balances, :level_realert_minutes, :sfdp_cluster, :sfdp_url,
                *POSITIVE_INTEGERS.map(&:to_sym)

    # base_dir resolves a relative state_file; for a file, its directory.
    def self.load(path)
      text = ERB.new(File.read(path)).result
      new(YAML.safe_load(text, aliases: true) || {}, base_dir: File.dirname(File.expand_path(path)))
    rescue Psych::SyntaxError => e
      raise ConfigError, "#{path}: #{e.message}"
    end

    def initialize(hash, base_dir: Dir.pwd)
      settings = DEFAULTS.merge(stringify(hash))

      @vote_account = pubkey!(settings, 'vote_account')
      @identity     = pubkey!(settings, 'identity')
      @name         = (settings['name'] || "#{@identity[0, 8]}…").to_s
      @nodes        = nodes!(settings['nodes'])
      @rpc_urls     = Array(settings['rpc_urls']).map { |u| u.to_s.strip }.reject(&:empty?)
      raise ConfigError, 'rpc_urls is empty' if @rpc_urls.empty?

      @rpc_urls.each { |u| url!(u, 'rpc_urls') }
      POSITIVE_INTEGERS.each { |k| instance_variable_set(:"@#{k}", positive_integer!(settings, k)) }

      @notify        = settings['notify'] || {}
      raise ConfigError, 'notify must be a mapping' unless @notify.is_a?(Hash)

      @heartbeat_url = blank?(settings['heartbeat_url']) ? nil : url!(settings['heartbeat_url'], 'heartbeat_url')
      @state_file    = File.expand_path(settings['state_file'].to_s, base_dir)
      @state_prefix  = state_prefix!(settings['state_prefix'])
      @balances      = balances!(settings['balances'])
      @level_realert_minutes = level_realert!(settings['level_realert_minutes'])
      @sfdp_cluster  = sfdp_cluster!(settings['sfdp_cluster'])
      @sfdp_url      = url!(settings['sfdp_url'], 'sfdp_url')
    end

    # The checks this config turns on, with their intervals in seconds.
    def schedule
      {
        'votes'    => votes_interval_seconds,
        'gossip'   => gossip_interval_seconds,
        'balances' => (balances_interval_seconds if balances.any?),
        'versions' => (versions_interval_seconds if sfdp_cluster)
      }.compact
    end

    private

    def stringify(value)
      case value
      when Hash  then value.to_h { |k, v| [k.to_s, stringify(v)] }
      when Array then value.map { |v| stringify(v) }
      else value
      end
    end

    def nodes!(raw)
      raise ConfigError, 'nodes must map each node name to its ip (and unstaked_identity for a standby)' unless raw.is_a?(Hash) && raw.any?

      nodes = raw.map do |name, node|
        raise ConfigError, "nodes.#{name} must be a mapping" unless node.is_a?(Hash)
        raise ConfigError, "nodes.#{name}.ip is missing" if blank?(node['ip'])

        unstaked = node['unstaked_identity']
        unstaked = blank?(unstaked) ? nil : pubkey!(node, 'unstaked_identity', "nodes.#{name}.")
        Node.new(name: name.to_s, ip: node['ip'].to_s, unstaked_identity: unstaked)
      end
      duplicate = nodes.group_by(&:ip).find { |_, same| same.size > 1 }
      raise ConfigError, "nodes #{duplicate[1].map(&:name).join(' and ')} share ip #{duplicate[0]}" if duplicate

      nodes
    end

    # Lets monitors for several validators share one store: every key is saved
    # as "<prefix>:<key>".
    def state_prefix!(raw)
      return nil if blank?(raw)
      raise ConfigError, "state_prefix may hold letters, digits, '_', '-' and '.', got #{raw.inspect}" unless raw.to_s.match?(/\A[\w.-]+\z/)

      raw.to_s
    end

    #   balances:
    #     identity:     { warning: 3, danger: 2 }
    #     vote_account: { warning: 5, danger: 2, critical: 0.83 }
    #
    # In SOL. Each account takes any of the levels, and a more severe level
    # must start at a lower balance.
    def balances!(raw)
      return [] if raw.nil?
      raise ConfigError, 'balances must map identity and/or vote_account to their levels' unless raw.is_a?(Hash)

      raw.map do |account, levels|
        raise ConfigError, "balances.#{account}: unknown account (#{BALANCE_ACCOUNTS.join(' or ')})" unless BALANCE_ACCOUNTS.include?(account)
        raise ConfigError, "balances.#{account} must map levels to SOL amounts" unless levels.is_a?(Hash) && levels.any?

        unknown = levels.keys - LEVELS
        raise ConfigError, "balances.#{account}: unknown level #{unknown.first} (#{LEVELS.join(', ')})" if unknown.any?

        lamports = LEVELS.filter_map do |level|
          next unless levels.key?(level)

          sol = levels[level]
          raise ConfigError, "balances.#{account}.#{level} must be a positive number of SOL, got #{sol.inspect}" unless sol.is_a?(Numeric) && sol.positive?

          [level, (sol * LAMPORTS_PER_SOL).round]
        end.to_h
        unless lamports.values.each_cons(2).all? { |more_severe, less_severe| more_severe < less_severe }
          raise ConfigError, "balances.#{account}: a more severe level must start at a lower balance (#{LEVELS.join(' < ')})"
        end

        BalanceRule.new(account: account, levels: lamports)
      end
    end

    def level_realert!(raw)
      raise ConfigError, 'level_realert_minutes must be a mapping' unless raw.is_a?(Hash)

      minutes = DEFAULTS['level_realert_minutes'].merge(raw)
      unknown = minutes.keys - LEVELS
      raise ConfigError, "level_realert_minutes: unknown level #{unknown.first} (#{LEVELS.join(', ')})" if unknown.any?

      minutes.each_key { |level| positive_integer!(minutes, level, 'level_realert_minutes.') }
      minutes
    end

    def sfdp_cluster!(raw)
      return nil if blank?(raw)
      raise ConfigError, "sfdp_cluster must be #{SFDP_CLUSTERS.join(' or ')}, got #{raw.inspect}" unless SFDP_CLUSTERS.include?(raw.to_s)

      raw.to_s
    end

    def pubkey!(settings, key, prefix = '')
      value = settings[key].to_s
      raise ConfigError, "#{prefix}#{key} is missing" if value.empty?
      raise ConfigError, "#{prefix}#{key} is not a base58 public key: #{value.inspect}" unless value.match?(PUBKEY)

      value
    end

    def positive_integer!(settings, key, prefix = '')
      value = settings[key]
      raise ConfigError, "#{prefix}#{key} must be a positive integer, got #{value.inspect}" unless value.is_a?(Integer) && value.positive?

      value
    end

    def url!(value, key)
      uri = URI.parse(value.to_s)
      raise ConfigError, "#{key}: #{value.to_s.inspect} is not an http(s) URL" unless uri.is_a?(URI::HTTP) && uri.host

      value.to_s
    rescue URI::InvalidURIError
      raise ConfigError, "#{key}: #{value.to_s.inspect} is not an http(s) URL"
    end

    def blank?(value) = value.nil? || value.to_s.strip.empty?
  end
end
