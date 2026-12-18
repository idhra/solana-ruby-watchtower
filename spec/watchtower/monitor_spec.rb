# frozen_string_literal: true

# The cluster is a fake RPC client serving canned answers; what is tested is what
# the monitor makes of them and what it sends.
RSpec.describe Watchtower::Monitor do
  class FakeCluster
    attr_accessor :slot, :last_vote, :delinquent, :node_pubkey, :found, :gossip, :error, :lamports, :versions, :epoch

    def initialize
      @slot, @last_vote, @delinquent, @node_pubkey, @found = 1000, 997, false, STAKED, true
      @gossip = [[STAKED, IP_1], [STANDBY_2, IP_2]]
      @lamports = { STAKED => 10 * 10**9, VOTE => 20 * 10**9 }
      @versions = { STAKED => '4.5.0', STANDBY_2 => '4.5.0' }
      # Epoch 1118, 1,000 slots in: 431,000 slots (about 48 h) left in it.
      @epoch = { 'epoch' => 1118, 'slotIndex' => 1000, 'slotsInEpoch' => 432_000 }
    end

    def label = 'fake-rpc'

    def call(method, params = [])
      raise error if error

      case method
      when 'getSlot' then slot
      when 'getVoteAccounts'
        account = { 'votePubkey' => VOTE, 'nodePubkey' => node_pubkey, 'lastVote' => last_vote }
        list = found ? [account] : []
        delinquent ? { 'current' => [], 'delinquent' => list } : { 'current' => list, 'delinquent' => [] }
      when 'getClusterNodes'
        gossip.map { |pubkey, ip| { 'pubkey' => pubkey, 'gossip' => "#{ip}:8000", 'version' => versions[pubkey] } }
      when 'getMultipleAccounts'
        { 'value' => params.first.map { |pk| lamports.key?(pk) ? { 'lamports' => lamports[pk] } : nil } }
      when 'getEpochInfo' then epoch
      end
    end
  end

  class Outbox
    attr_reader :sent
    attr_accessor :working

    def initialize
      @sent = []
      @working = true
    end

    def deliver(text)
      @sent << text
      working
    end
  end

  let(:cluster)   { FakeCluster.new }
  let(:outbox)    { Outbox.new }
  let(:store)     { Watchtower::Stores::MemoryStore.new }
  let(:heartbeat) { instance_double(Watchtower::Heartbeat, ping: true) }
  let(:now)       { [Time.utc(2026, 11, 18, 12, 0, 0)] }
  let(:monitor) do
    described_class.new(Watchtower::Config.new(base_settings), store: store, notifier: outbox, heartbeat: heartbeat,
                                                               rpc: Watchtower::RpcPool.new([cluster]), logger: null_logger,
                                                               clock: -> { now[0] })
  end

  def advance(seconds) = now[0] += seconds
  def sent = outbox.sent
  def state(key) = store.fetch(key)

  it 'posts nothing while all is well' do
    3.times do
      monitor.check_votes
      monitor.check_gossip
    end
    expect(sent).to be_empty
    expect(state('voting').last_message).to eq('voting, 3 slots behind the tip')
    expect(state('node:node-2').last_message).to eq('node-2 is in gossip as standby')
  end

  it 'tags every message with the validator name' do
    cluster.last_vote = 1
    2.times { monitor.check_votes }
    expect(sent.last).to start_with('[test] 🚨 voting:')
  end

  describe 'votes' do
    it 'alerts on the second lagging check and reports recovery' do
      cluster.last_vote = 800
      monitor.check_votes
      expect(sent).to be_empty
      monitor.check_votes
      expect(sent.last).to include('voting: last vote 200 slots behind the tip (limit 100)')

      cluster.last_vote = 999
      monitor.check_votes
      expect(sent.last).to include('RESOLVED voting')
    end

    it 'names delinquency' do
      cluster.delinquent = true
      cluster.last_vote = 500
      2.times { monitor.check_votes }
      expect(sent.last).to include('DELINQUENT')
    end

    it 'alerts when the vote account is missing' do
      cluster.found = false
      2.times { monitor.check_votes }
      expect(sent.last).to include('is in neither the current nor the delinquent list')
    end

    it 'alerts when the vote account points at another identity' do
      cluster.node_pubkey = STANDBY_1
      2.times { monitor.check_votes }
      expect(sent).to include(a_string_including("vote_identity: vote account identity is #{STANDBY_1}"))
    end

    it 'treats RPC blindness as its own alert and leaves the voting state alone' do
      cluster.last_vote = 800
      2.times { monitor.check_votes }
      sent.clear

      cluster.error = RuntimeError.new('HTTP 429')
      4.times { monitor.check_votes }
      expect(sent).to eq(['[test] 🚨 rpc:votes: every RPC endpoint failed: fake-rpc: HTTP 429'])
      expect(state('voting')).to be_alerting
    end

    it 'pings the heartbeat after every completed run, even a blind one' do
      monitor.check_votes
      cluster.error = RuntimeError.new('down')
      monitor.check_votes
      expect(heartbeat).to have_received(:ping).twice
    end

    it 'does not ping when the run crashes' do
      allow(store).to receive(:save).and_raise(IOError, 'disk full')
      expect { monitor.check_votes }.to raise_error(IOError)
      expect(heartbeat).not_to have_received(:ping)
    end

    it 'sends an undelivered alert again on the next run' do
      outbox.working = false
      cluster.last_vote = 1
      3.times { monitor.check_votes }
      expect(sent.size).to eq(2)
      expect(state('voting')).not_to be_alerting
    end
  end

  describe 'gossip' do
    it 'alerts at once when a node is missing' do
      cluster.gossip = [[STAKED, IP_1]]
      monitor.check_gossip
      expect(sent).to eq(["[test] 🚨 node:node-2: node-2 (#{IP_2}) is not in gossip: the node is down or cut off"])
    end

    it 'alerts when a node runs an identity that is neither of its keys' do
      cluster.gossip = [[STAKED, IP_1], [STANDBY_1, IP_2]]
      monitor.check_gossip
      expect(sent.last).to include('node:node-2: node-2 is in gossip as Standby1…, neither the staked identity nor its own standby key')
    end

    it 'alerts when the staked identity gossips from an unknown host' do
      cluster.gossip = [[STAKED, '203.0.113.99'], [STANDBY_1, IP_1], [STANDBY_2, IP_2]]
      monitor.check_gossip
      expect(sent).to include(a_string_including('staked:gossip: staked identity in gossip on UNKNOWN HOST 203.0.113.99'))
    end

    it 'alerts when the staked identity is not in gossip' do
      cluster.gossip = [[STANDBY_1, IP_1], [STANDBY_2, IP_2]]
      monitor.check_gossip
      expect(sent).to include(a_string_including('staked:gossip: staked identity Stake111… is not in gossip'))
    end

    it 'reports a single role switch without a double-active alert' do
      monitor.check_gossip
      advance(120)
      cluster.gossip = [[STAKED, IP_2], [STANDBY_1, IP_1]]
      monitor.check_gossip
      expect(sent).to eq(["[test] ℹ️ staked identity moved from node-1 (#{IP_1}) to node-2 (#{IP_2})"])
      expect(state('staked:location')).not_to be_alerting
    end

    it 'calls a flip-flopping address double-active, and clears it after the window' do
      on1 = [[STAKED, IP_1], [STANDBY_2, IP_2]]
      on2 = [[STAKED, IP_2], [STANDBY_1, IP_1]]
      [on1, on2, on1].each do |table|
        cluster.gossip = table
        monitor.check_gossip
        advance(120)
      end
      expect(sent.last).to include('staked:location: ', 'changed 2 times in 15 min', 'BOTH NODES MAY BE RUNNING THE STAKED IDENTITY')

      advance(16 * 60)
      monitor.check_gossip
      expect(sent.last).to include('RESOLVED staked:location')
    end

    context 'with two endpoints' do
      let(:other) { FakeCluster.new.tap { |c| c.define_singleton_method(:label) { 'other-rpc' } } }
      let(:monitor) do
        described_class.new(Watchtower::Config.new(base_settings), store: store, notifier: outbox, heartbeat: nil,
                                                                   rpc: Watchtower::RpcPool.new([cluster, other]),
                                                                   logger: null_logger, clock: -> { now[0] })
      end

      it 'does not call a node missing when only one endpoint lacks it' do
        cluster.gossip = [[STAKED, IP_1]]
        monitor.check_gossip
        expect(sent).to be_empty
        expect(state('node:node-2').last_message).to eq('node-2 is in gossip as standby')
        expect(state('rpc:gossip').last_message).to eq('answering via fake-rpc, other-rpc')
      end

      it 'alerts when every endpoint lacks the node' do
        cluster.gossip = other.gossip = [[STAKED, IP_1]]
        monitor.check_gossip
        expect(sent).to eq(["[test] 🚨 node:node-2: node-2 (#{IP_2}) is not in gossip: the node is down or cut off"])
      end

      it 'uses the endpoints that answer when one fails' do
        other.error = RuntimeError.new('HTTP 429')
        cluster.gossip = [[STAKED, IP_1]]
        monitor.check_gossip
        expect(sent.last).to include("node-2 (#{IP_2}) is not in gossip")
        expect(state('rpc:gossip')).not_to be_alerting
      end

      it 'takes the staked address from the first endpoint, so disagreement is not a flip' do
        other.gossip = [[STAKED, IP_2], [STANDBY_1, IP_1]]
        3.times do
          monitor.check_gossip
          advance(120)
        end
        expect(sent.grep(/moved|staked:location/)).to be_empty
        expect(state('staked:gossip').last_message).to eq("staked identity in gossip on node-1 (#{IP_1})")
      end
    end

    describe 'ip drift' do
      let(:new_ip) { '203.0.113.99' }

      it 'notes once when a standby key gossips from an address not in the config' do
        cluster.gossip = [[STAKED, IP_1], [STANDBY_2, new_ip]]
        3.times { monitor.check_gossip }
        drift = sent.grep(/standby key/)
        expect(drift).to eq(["[test] ℹ️ node-2's standby key StandbyT… gossips from UNKNOWN HOST #{new_ip}, " \
                             "not its configured ip #{IP_2}. If the node was re-addressed, update nodes.node-2.ip in the config"])
        expect(state('drift:node-2')).not_to be_alerting
      end

      it 'notes when the key is back on its configured ip' do
        cluster.gossip = [[STAKED, IP_1], [STANDBY_2, new_ip]]
        monitor.check_gossip
        cluster.gossip = [[STAKED, IP_1], [STANDBY_2, IP_2]]
        2.times { monitor.check_gossip }
        expect(sent.last).to eq("[test] ℹ️ node-2's standby key is no longer gossiping from #{new_ip}")
        expect(sent.grep(/no longer gossiping/).size).to eq(1)
      end

      it 'names a configured node when the keys look swapped' do
        cluster.gossip = [[STAKED, IP_2], [STANDBY_1, IP_1], [STANDBY_2, IP_1]]
        monitor.check_gossip
        expect(sent).to include(a_string_including("node-2's standby key StandbyT… gossips from node-1 (#{IP_1})"))
      end

      it 'says nothing while every standby key is where the config says' do
        3.times { monitor.check_gossip }
        expect(sent).to be_empty
        expect(state('drift:node-2').last_message).to eq("node-2's standby key is on its configured ip, or not in gossip")
      end

      it 'offers the notice again when delivery fails' do
        cluster.gossip = [[STAKED, IP_1], [STANDBY_2, new_ip]]
        outbox.working = false
        monitor.check_gossip
        outbox.working = true
        monitor.check_gossip
        expect(sent.grep(/gossips from UNKNOWN HOST/).size).to eq(2)
        monitor.check_gossip
        expect(sent.grep(/gossips from UNKNOWN HOST/).size).to eq(2)
      end
    end

    it 'handles a single node with no standby key' do
      settings = base_settings('nodes' => { 'solo' => { 'ip' => IP_1 } })
      solo = described_class.new(Watchtower::Config.new(settings), store: store, notifier: outbox, heartbeat: nil,
                                                                    rpc: Watchtower::RpcPool.new([cluster]), logger: null_logger)
      cluster.gossip = [[STAKED, IP_1]]
      solo.check_gossip
      expect(sent).to be_empty
    end
  end

  describe 'balances' do
    let(:settings) do
      base_settings('balances' => { 'identity' => { 'warning' => 3, 'danger' => 2 },
                                    'vote_account' => { 'warning' => 5, 'danger' => 2, 'critical' => 0.83 } })
    end
    let(:monitor) do
      described_class.new(Watchtower::Config.new(settings), store: store, notifier: outbox, heartbeat: nil,
                                                            rpc: Watchtower::RpcPool.new([cluster]), logger: null_logger,
                                                            clock: -> { now[0] })
    end

    def sol(amount) = (amount * 10**9).round

    it 'posts nothing above every level' do
      monitor.check_balances
      expect(sent).to be_empty
      expect(state('balance:vote_account').last_message).to eq('vote account Vote1111… holds 20 SOL')
      expect(state('balance:identity').last_message).to eq('identity Stake111… holds 10 SOL')
    end

    it 'sends each level as the balance falls, then RESOLVED' do
      [4.5, 1.5, 0.8].each do |amount|
        cluster.lamports[VOTE] = sol(amount)
        monitor.check_balances
      end
      expect(sent).to eq([
        '[test] ⚠️ WARNING balance:vote_account: vote account Vote1111… holds 4.5 SOL, below the warning level of 5 SOL',
        '[test] 🚨 DANGER (was WARNING) balance:vote_account: vote account Vote1111… holds 1.5 SOL, below the danger level of 2 SOL',
        '[test] 🆘 CRITICAL (was DANGER) balance:vote_account: vote account Vote1111… holds 0.8 SOL, below the critical level of 0.83 SOL'
      ])

      cluster.lamports[VOTE] = sol(3)
      monitor.check_balances
      expect(sent.last).to start_with('[test] ⚠️ WARNING (was CRITICAL) balance:vote_account:')

      cluster.lamports[VOTE] = sol(6)
      monitor.check_balances
      expect(sent.last).to eq('[test] ✅ RESOLVED balance:vote_account: vote account Vote1111… holds 6 SOL')
      expect(state('balance:vote_account')).not_to be_alerting
    end

    it 'reminds on the interval of the level it is at' do
      cluster.lamports[STAKED] = sol(1.9)
      monitor.check_balances
      advance(119 * 60)
      monitor.check_balances
      expect(sent.size).to eq(1)
      advance(60)
      monitor.check_balances
      expect(sent.last).to start_with('[test] 🚨 STILL DANGER balance:identity:')
    end

    it 'counts a missing account as empty' do
      cluster.lamports.delete(VOTE)
      monitor.check_balances
      expect(sent.last).to include('CRITICAL', 'holds 0 SOL')
    end

    it 'sends a level change again when the notifier failed' do
      outbox.working = false
      cluster.lamports[STAKED] = sol(2.5)
      monitor.check_balances
      outbox.working = true
      monitor.check_balances
      expect(sent.size).to eq(2)
      expect(sent.last).to start_with('[test] ⚠️ WARNING balance:identity:')
      expect(state('balance:identity')).to be_alerting
    end

    it 'leaves the balances alone while RPC is down' do
      cluster.lamports[STAKED] = sol(2.5)
      monitor.check_balances
      cluster.error = RuntimeError.new('HTTP 503')
      4.times { monitor.check_balances }
      expect(sent.last).to include('rpc:balances: every RPC endpoint failed')
      expect(state('balance:identity').data).to eq('level' => 'warning')
    end

    it 'refuses to run without balances in the config' do
      plain = described_class.new(Watchtower::Config.new(base_settings), store: store, notifier: outbox, heartbeat: nil,
                                                                          rpc: Watchtower::RpcPool.new([cluster]), logger: null_logger)
      expect { plain.run('balances') }.to raise_error(Watchtower::ConfigError, /balances:/)
    end
  end

  describe 'versions' do
    class FakeSfdp
      attr_accessor :rows, :error, :calls

      def initialize
        @calls = 0
        @rows = [1117, 1118, 1119, 1120].map { |e| row(e, agave: '4.5.0', firedancer: '26.11.2') }
      end

      def row(epoch, agave:, firedancer:, agave_max: nil)
        { 'epoch' => epoch, 'agave_min_version' => agave, 'agave_max_version' => agave_max,
          'firedancer_min_version' => 'client not allowed', 'firedancer_max_version' => nil,
          'firedancer_full_min_version' => firedancer, 'firedancer_full_max_version' => nil }
      end

      def host = 'sfdp.example'

      def fetch(cluster)
        @calls += 1
        raise Watchtower::Sfdp::Error, 'sfdp.example answered HTTP 502' if error
        raise "asked for #{cluster}" unless cluster == 'testnet'

        rows
      end
    end

    let(:sfdp) { FakeSfdp.new }
    let(:monitor) do
      described_class.new(Watchtower::Config.new(base_settings('sfdp_cluster' => 'testnet')),
                          store: store, notifier: outbox, heartbeat: nil, sfdp: sfdp,
                          rpc: Watchtower::RpcPool.new([cluster]), logger: null_logger, clock: -> { now[0] })
    end

    it 'posts nothing while every key meets the requirements' do
      monitor.check_versions
      expect(sent).to be_empty
      expect(state('version:staked').last_message).to eq('staked identity runs agave 4.5.0, within SFDP requirements')
      expect(state('version:node-2').last_message).to eq('node-2 standby runs agave 4.5.0, within SFDP requirements')
      expect(state('sfdp').last_message).to eq('requirements for epochs 1117–1120 from sfdp.example')
    end

    it 'skips a key that is not in gossip' do
      monitor.check_versions
      expect(store.all.map(&:key)).not_to include('version:node-1')
    end

    it 'warns ahead of an epoch that raises the minimum' do
      sfdp.rows[3] = sfdp.row(1120, agave: '4.5.1', firedancer: '26.12.0')
      monitor.check_versions
      expect(sent).to include('[test] ⚠️ WARNING version:staked: staked identity: agave 4.5.0 is below the minimum 4.5.1 ' \
                              'required from epoch 1120 (starts in about 4 days)')
    end

    it 'is a danger once the current epoch requires more' do
      sfdp.rows[1] = sfdp.row(1118, agave: '4.5.1', firedancer: '26.12.0')
      monitor.check_versions
      expect(sent).to include('[test] 🚨 DANGER version:staked: staked identity: agave 4.5.0 is below the minimum 4.5.1 ' \
                              'required in epoch 1118')
    end

    it 'reads Firedancer and bars Frankendancer by version number' do
      cluster.versions = { STAKED => '26.11.4', STANDBY_2 => '0.9.3' }
      monitor.check_versions
      expect(state('version:staked')).not_to be_alerting
      expect(sent).to eq(['[test] 🚨 DANGER version:node-2: node-2 standby: frankendancer 0.9.3: client not allowed ' \
                          'required in epoch 1118'])
    end

    it 'flags a version above the maximum' do
      sfdp.rows[1] = sfdp.row(1118, agave: '4.4.0', firedancer: '26.11.2', agave_max: '4.4.9')
      monitor.check_versions
      expect(sent.first).to include('agave 4.5.0 is above the maximum 4.4.9')
    end

    it 'refetches the requirements only after sfdp_refresh_minutes' do
      monitor.check_versions
      advance(59 * 60)
      monitor.check_versions
      expect(sfdp.calls).to eq(1)
      advance(60)
      monitor.check_versions
      expect(sfdp.calls).to eq(2)
    end

    it 'keeps using the last requirements while the API is down, and alerts on the fourth failure' do
      sfdp.rows[3] = sfdp.row(1120, agave: '4.5.1', firedancer: '26.12.0')
      monitor.check_versions
      sent.clear
      sfdp.error = true
      4.times do
        advance(3600)
        monitor.check_versions
      end
      expect(sent).to eq(['[test] 🚨 sfdp: SFDP requirements unavailable: sfdp.example answered HTTP 502; ' \
                          'using the requirements fetched before'])
      expect(state('version:staked').data).to eq('level' => 'warning')
    end

    it 'does nothing to the versions with no requirements at all' do
      sfdp.error = true
      monitor.check_versions
      expect(store.all.map(&:key)).to contain_exactly('sfdp', 'rpc:versions')
    end
  end

  describe 'state_prefix' do
    it 'keeps two validators apart in one store, with unprefixed alerts' do
      other = described_class.new(Watchtower::Config.new(base_settings('name' => 'other', 'state_prefix' => 'testnet')),
                                  store: store, notifier: outbox, heartbeat: nil,
                                  rpc: Watchtower::RpcPool.new([FakeCluster.new.tap { |c| c.last_vote = 1 }]),
                                  logger: null_logger)
      2.times do
        monitor.check_votes
        other.check_votes
      end
      expect(sent).to eq(['[other] 🚨 voting: last vote 999 slots behind the tip (limit 100)'])
      expect(store.fetch('voting')).not_to be_alerting
      expect(store.fetch('testnet:voting')).to be_alerting
    end
  end

  it 'rejects an unknown check name' do
    expect { monitor.run('everything') }.to raise_error(ArgumentError, /votes, gossip, balances, versions/)
  end
end
