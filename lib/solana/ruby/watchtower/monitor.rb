# frozen_string_literal: true

require 'logger'

module Solana::Ruby::Watchtower
  # Runs the checks for one validator and turns their results into alerts.
  #
  #   monitor.check_votes     # every 30s: is the staked identity voting?
  #   monitor.check_gossip    # every 2 min: are the nodes up, is only one staked?
  #   monitor.check_balances  # every 5 min, with balances: set
  #   monitor.check_versions  # every 10 min, with sfdp_cluster: set
  #
  # Each check key keeps a CheckState in the store, and posts when it goes bad,
  # every realert_minutes while it stays bad, and when it recovers:
  #
  #   rpc:votes, rpc:gossip   every RPC endpoint failed
  #   voting                  last vote too far behind the tip, or delinquent
  #   vote_identity           the vote account points at another identity
  #   staked:gossip           staked identity absent from gossip, or on an unknown host
  #   staked:location         staked identity's address flipping between hosts
  #   node:<name>             a node absent from gossip, or running a key it should not
  #
  # and, leveled (warning, danger, critical; a message on every change of level):
  #
  #   rpc:balances            every RPC endpoint failed
  #   balance:identity        balance below a configured level
  #   balance:vote_account
  #   rpc:versions, sfdp      every RPC endpoint, or the SFDP API, failed
  #   version:staked          the staked identity's version fails SFDP's
  #   version:<name>          requirements now (danger) or in a coming epoch (warning)
  class Monitor
    CHECKS = %w[votes gossip balances versions].freeze

    # Version alerts use two of the levels.
    VERSION_NOW      = 'danger'
    VERSION_UPCOMING = 'warning'
    ICONS = { 'critical' => '🆘', 'danger' => '🚨', 'warning' => '⚠️' }.freeze
    # Alpenglow's target slot time; only used to say roughly when an epoch starts.
    SECONDS_PER_SLOT = 0.4

    # The check that writes each state key, for listing states by check.
    def self.check_for(key)
      case key
      when 'rpc:votes', 'voting', 'vote_identity'         then 'votes'
      when 'rpc:balances', /\Abalance:/                   then 'balances'
      when 'rpc:versions', 'sfdp', /\Aversion:/           then 'versions'
      else 'gossip'
      end
    end

    attr_reader :config, :store, :notifier

    def initialize(config, store: nil, notifier: nil, rpc: nil, heartbeat: :from_config, sfdp: nil,
                   logger: Logger.new($stdout), clock: -> { Time.now.utc })
      @config   = config
      @logger   = logger
      @store    = store || Stores::FileStore.new(config.state_file)
      @store    = Stores::PrefixedStore.new(@store, config.state_prefix) if config.state_prefix
      @sfdp     = sfdp || Sfdp.new(config.sfdp_url, timeout: config.rpc_timeout_seconds)
      @notifier = notifier || Notifiers.build(config.notify, logger: logger)
      @rpc      = rpc || RpcPool.from_urls(config.rpc_urls, timeout: config.rpc_timeout_seconds)
      @heartbeat = heartbeat == :from_config ? (config.heartbeat_url && Heartbeat.new(config.heartbeat_url, logger: logger)) : heartbeat
      @clock = clock
    end

    def run(check)
      case check.to_s
      when 'votes'  then check_votes
      when 'gossip' then check_gossip
      when 'balances' then check_balances
      when 'versions' then check_versions
      else raise ArgumentError, "unknown check #{check.inspect} (#{CHECKS.join(', ')})"
      end
    end

    def check_votes
      answer = rpc_answer('rpc:votes', config.rpc_failures_to_alert) { |rpc| Observe.vote_account(rpc, config.vote_account) }
      # Unknown is not bad: the other checks keep their state until RPC is back.
      if answer
        evaluate_voting(answer.value)
        evaluate_vote_identity(answer.value) if answer.value.found
      end
      # After every completed run, whatever it found: the heartbeat proves the
      # monitor is alive, the alerts above say what it saw.
      @heartbeat&.ping
    end

    def check_gossip
      pubkeys = [config.identity, *config.nodes.map(&:unstaked_identity).compact]
      answers = rpc_answers('rpc:gossip', config.failures_to_alert) do |rpc|
        Observe.gossip(rpc, pubkeys: pubkeys, ips: config.nodes.map(&:ip))
      end
      return unless answers

      # Every endpoint keeps its own copy of the gossip table, and one can lack a
      # node for hours while answering without error. An entry counts if any
      # endpoint has it; the staked address comes from the first endpoint that
      # has one, so endpoints that disagree do not look like address flips.
      entries = answers.flat_map(&:value).uniq
      staked  = answers.lazy.filter_map { |a| a.value.find { |e| e.pubkey == config.identity } }.first
      evaluate_staked_gossip(staked)
      evaluate_staked_location(staked.ip) if staked
      config.nodes.each do |node|
        evaluate_node(node, entries.select { |e| e.ip == node.ip })
        evaluate_drift(node, entries) if node.unstaked_identity
      end
    end

    def check_balances
      raise ConfigError, 'the balances check needs balances: in the config' if config.balances.empty?

      pubkeys = config.balances.map { |rule| balance_pubkey(rule.account) }
      answer  = rpc_answer('rpc:balances', config.rpc_failures_to_alert) { |rpc| Observe.balances(rpc, pubkeys) }
      return unless answer

      config.balances.zip(answer.value).each { |rule, lamports| evaluate_balance(rule, lamports) }
    end

    def check_versions
      raise ConfigError, 'the versions check needs sfdp_cluster: in the config' unless config.sfdp_cluster

      requirements = sfdp_requirements
      targets = version_targets
      answers = rpc_answers('rpc:versions', config.rpc_failures_to_alert) do |rpc|
        [Observe.epoch_info(rpc), Observe.versions(rpc, targets.values)]
      end
      return unless answers && requirements

      # As with gossip, an identity counts if any endpoint has it.
      epoch    = answers.first.value.first
      versions = answers.map { |a| a.value.last }.reduce { |all, more| more.merge(all) }
      targets.each do |label, pubkey|
        # Absent from gossip says nothing about its version; the gossip check
        # reports the absence.
        evaluate_version(label, versions[pubkey], epoch, requirements) if versions[pubkey]
      end
    end

    private

    def balance_pubkey(account) = account == 'identity' ? config.identity : config.vote_account

    def evaluate_balance(rule, lamports)
      level  = Config::LEVELS.find { |l| rule.levels[l] && lamports < rule.levels[l] }
      what   = "#{rule.account.tr('_', ' ')} #{short(balance_pubkey(rule.account))} holds #{sol(lamports)} SOL"
      detail = level ? ", below the #{level} level of #{sol(rule.levels[level])} SOL" : ''
      evaluate_level("balance:#{rule.account}", level, "#{what}#{detail}")
    end

    # The staked identity, wherever it runs, and each node's standby key.
    def version_targets
      { 'staked' => config.identity }.merge(config.nodes.select(&:unstaked_identity).to_h { |n| [n.name, n.unstaked_identity] })
    end

    def evaluate_version(label, version, epoch, requirements)
      now_row  = requirements.select { |r| r.epoch <= epoch.epoch }.max_by(&:epoch) || requirements.first
      problem  = Sfdp.problem(version, now_row)
      upcoming = requirements.select { |r| r.epoch > epoch.epoch }.lazy
                             .filter_map { |r| (p = Sfdp.problem(version, r)) && [r, p] }.first
      who = label == 'staked' ? 'staked identity' : "#{label} standby"

      level, message =
        if problem
          [VERSION_NOW, "#{who}: #{problem} required in epoch #{epoch.epoch}"]
        elsif upcoming
          row, why = upcoming
          [VERSION_UPCOMING, "#{who}: #{why} required from epoch #{row.epoch} (#{starts_in(row.epoch, epoch)})"]
        else
          [nil, "#{who} runs #{Sfdp.client(version)} #{version}, within SFDP requirements"]
        end
      evaluate_level("version:#{label}", level, message)
    end

    def starts_in(target, epoch)
      slots = (epoch.slots_in_epoch - epoch.slot_index) + ((target - epoch.epoch - 1) * epoch.slots_in_epoch)
      hours = (slots * SECONDS_PER_SLOT / 3600.0).round
      hours < 48 ? "starts in about #{hours} h" : "starts in about #{(hours / 24.0).round} days"
    end

    # The requirements, refetched every sfdp_refresh_minutes. When the API is
    # down the last ones fetched are used, and the sfdp check alerts after as
    # many failures as an RPC check.
    def sfdp_requirements
      state  = store.fetch('sfdp')
      cached = state.data['cluster'] == config.sfdp_cluster ? state.data['rows'] : nil
      fetched_at = state.data['fetched_at'] && Time.iso8601(state.data['fetched_at'])
      fresh = cached && fetched_at && @clock.call - fetched_at < config.sfdp_refresh_minutes * 60

      unless fresh
        begin
          cached = @sfdp.fetch(config.sfdp_cluster)
          state.data = { 'cluster' => config.sfdp_cluster, 'rows' => cached, 'fetched_at' => @clock.call.utc.iso8601 }
          epochs = cached.map { |r| r['epoch'] }
          evaluate_state(state, ok: true, message: "requirements for epochs #{epochs.min}–#{epochs.max} from #{@sfdp.host}",
                                failures_to_alert: config.rpc_failures_to_alert)
        rescue Sfdp::Error => e
          note = cached ? '; using the requirements fetched before' : ''
          evaluate_state(state, ok: false, message: "SFDP requirements unavailable: #{e.message}#{note}",
                                failures_to_alert: config.rpc_failures_to_alert)
        end
      end
      cached&.map { |row| Sfdp.requirement(row) }
    end

    # A check with levels: a message whenever the level changes, a reminder
    # every level_realert_minutes[level] while it holds, and RESOLVED when it
    # clears. As with other alerts, nothing is recorded as sent until the
    # notifier takes it, so a failed delivery is tried again next run.
    def evaluate_level(key, level, message)
      state    = store.fetch(key)
      now      = @clock.call
      previous = state.data['level']
      state.last_message    = message
      state.last_checked_at = now
      state.consecutive_failures = level ? state.consecutive_failures + 1 : 0

      text =
        if level.nil?
          "✅ RESOLVED #{key}: #{message}" if previous
        elsif level != previous
          was = previous ? " (was #{previous.upcase})" : ''
          "#{ICONS[level]} #{level.upcase}#{was} #{key}: #{message}"
        elsif state.last_alerted_at.nil? || now - state.last_alerted_at >= config.level_realert_minutes[level] * 60
          "#{ICONS[level]} STILL #{level.upcase} #{key}: #{message}"
        end

      @logger.debug("#{key}: #{level || 'ok'}: #{message}")
      if text
        @logger.warn(text)
        if @notifier.deliver(tag(text))
          state.data = level ? { 'level' => level } : {}
          state.alerting = !level.nil?
          state.last_alerted_at = level && now
          state.failing_since = level && (state.failing_since || now)
        end
      end
      store.save(state)
      state
    end

    def sol(lamports)
      format('%.4f', lamports.to_f / Config::LAMPORTS_PER_SOL).sub(/\.?0+\z/, '')
    end

    def rpc_answer(key, failures_to_alert)
      answer = @rpc.first_answer { |rpc| yield rpc }
      evaluate(key, ok: true, message: "answering via #{answer.label}", failures_to_alert: failures_to_alert)
      answer
    rescue RpcPool::AllFailed => e
      evaluate(key, ok: false, message: "every RPC endpoint failed: #{e.message}", failures_to_alert: failures_to_alert)
      nil
    end

    def rpc_answers(key, failures_to_alert)
      answers = @rpc.every_answer { |rpc| yield rpc }
      evaluate(key, ok: true, message: "answering via #{answers.map(&:label).join(', ')}", failures_to_alert: failures_to_alert)
      answers
    rescue RpcPool::AllFailed => e
      evaluate(key, ok: false, message: "every RPC endpoint failed: #{e.message}", failures_to_alert: failures_to_alert)
      nil
    end

    def evaluate_voting(vote)
      unless vote.found
        return evaluate('voting', ok: false,
                                  message: "vote account #{short(config.vote_account)} is in neither the current nor the delinquent list")
      end

      lag = [vote.slot - vote.last_vote, 0].max
      ok, message =
        if vote.delinquent
          [false, "DELINQUENT: last vote at slot #{vote.last_vote}, #{lag} slots behind"]
        elsif lag > config.max_vote_lag_slots
          [false, "last vote #{lag} slots behind the tip (limit #{config.max_vote_lag_slots})"]
        else
          [true, "voting, #{lag} slots behind the tip"]
        end
      evaluate('voting', ok: ok, message: message)
    end

    def evaluate_vote_identity(vote)
      ok = vote.node_pubkey == config.identity
      evaluate('vote_identity', ok: ok,
                                message: if ok
                                           "vote account identity is #{short(config.identity)}"
                                         else
                                           "vote account identity is #{vote.node_pubkey}, expected #{config.identity}"
                                         end)
    end

    # Gossip runs every couple of minutes, so a single miss is reported.
    def evaluate_staked_gossip(staked)
      # An address that is neither node means the staked key is running somewhere
      # else: a leaked key, or a node added without updating the config.
      ok = staked && config.nodes.any? { |n| n.ip == staked.ip }
      message = staked ? "staked identity in gossip on #{where(staked.ip)}" : "staked identity #{short(config.identity)} is not in gossip"
      evaluate('staked:gossip', ok: ok ? true : false, message: message, failures_to_alert: 1)
    end

    # Gossip keeps one address per identity, whichever node pushed last. One node
    # holding the staked identity gives a steady address; two nodes holding it make
    # the address flip between them. A single change is a role switch, reported
    # but not alarming.
    def evaluate_staked_location(ip)
      state  = store.fetch('staked:location')
      now    = @clock.call
      window = config.double_active_window_minutes * 60
      previous = state.data['ip']
      moves = Array(state.data['moves']).map { |t| Time.iso8601(t) }.select { |t| t > now - window }

      if previous && previous != ip
        moves << now
        @notifier.deliver(tag("ℹ️ staked identity moved from #{where(previous)} to #{where(ip)}")) if moves.size < config.double_active_moves
      end
      state.data = { 'ip' => ip, 'moves' => moves.map { |t| t.utc.iso8601 } }

      double = moves.size >= config.double_active_moves
      message = if double
                  "staked identity's gossip address changed #{moves.size} times in #{config.double_active_window_minutes} min, " \
                    "now #{where(ip)}: BOTH NODES MAY BE RUNNING THE STAKED IDENTITY"
                else
                  "staked identity steady on #{where(ip)}"
                end
      evaluate_state(state, ok: !double, message: message, failures_to_alert: 1)
    end

    def evaluate_node(node, here)
      expected = { config.identity => 'staked' }
      expected[node.unstaked_identity] = 'standby' if node.unstaked_identity
      known = here.filter_map { |e| expected[e.pubkey] }

      ok, message =
        if here.empty?
          [false, "#{node.name} (#{node.ip}) is not in gossip: the node is down or cut off"]
        elsif known.empty?
          [false, "#{node.name} is in gossip as #{here.map { |e| short(e.pubkey) }.join(', ')}, " \
                  'neither the staked identity nor its own standby key']
        else
          [true, "#{node.name} is in gossip as #{known.uniq.join(' + ')}"]
        end
      evaluate("node:#{node.name}", ok: ok, message: message, failures_to_alert: 1)
    end

    # A node's standby key gossiping from an address other than the node's
    # configured ip: usually the node was re-addressed or moved and the config is
    # stale. The configured ips stay the allowlist the other checks trust, so this
    # never changes them. It's informational: one message when the addresses
    # change, one when the key is back where the config says.
    def evaluate_drift(node, entries)
      state    = store.fetch("drift:#{node.name}")
      foreign  = entries.select { |e| e.pubkey == node.unstaked_identity && e.ip != node.ip }.map(&:ip).uniq.sort
      previous = Array(state.data['ips'])
      state.last_checked_at = @clock.call

      if foreign.any?
        state.last_message = "#{node.name}'s standby key #{short(node.unstaked_identity)} gossips from " \
                             "#{foreign.map { |ip| where(ip) }.join(', ')}, not its configured ip #{node.ip}"
        text = "ℹ️ #{state.last_message}. If the node was re-addressed, update nodes.#{node.name}.ip in the config"
      else
        state.last_message = "#{node.name}'s standby key is on its configured ip, or not in gossip"
        text = "ℹ️ #{node.name}'s standby key is no longer gossiping from #{previous.join(', ')}" if previous.any?
      end

      # Recorded only once delivered, so a failed notice is offered again next run.
      state.data = { 'ips' => foreign } if foreign == previous || @notifier.deliver(tag(text))
      store.save(state)
    end

    def evaluate(key, ok:, message:, failures_to_alert: config.failures_to_alert)
      evaluate_state(store.fetch(key), ok: ok, message: message, failures_to_alert: failures_to_alert)
    end

    def evaluate_state(state, ok:, message:, failures_to_alert:)
      now = @clock.call
      alert = state.observe(ok: ok, message: message, now: now, failures_to_alert: failures_to_alert,
                            realert_after: config.realert_minutes * 60)
      @logger.debug("#{state.key}: #{ok ? 'ok' : 'FAIL'}: #{message}")
      if alert
        @logger.warn(alert.text)
        state.acknowledge(alert, now) if @notifier.deliver(tag(alert.text))
      end
      store.save(state)
      state
    end

    # Names the validator, so one chat can take alerts for several.
    def tag(text) = "[#{config.name}] #{text}"

    def where(ip)
      node = config.nodes.find { |n| n.ip == ip }
      node ? "#{node.name} (#{ip})" : "UNKNOWN HOST #{ip}"
    end

    def short(pubkey) = "#{pubkey.to_s[0, 8]}…"
  end
end
