# frozen_string_literal: true

RSpec.describe Watchtower::Sfdp do
  let(:url) { 'https://api.solana.org/api/community/v1/sfdp_required_versions' }
  let(:sfdp) { described_class.new(url) }
  let(:row) do
    { 'cluster' => 'testnet', 'epoch' => 1120, 'agave_min_version' => '4.5.1', 'agave_max_version' => nil,
      'firedancer_min_version' => 'client not allowed', 'firedancer_max_version' => nil,
      'firedancer_full_min_version' => '26.12.0', 'firedancer_full_max_version' => nil,
      'inherited_from_prev_epoch' => false }
  end

  describe '#fetch' do
    it 'asks for the cluster and returns the version fields by epoch' do
      later = row.merge('epoch' => 1121)
      stub_request(:get, "#{url}?cluster=testnet").to_return(body: JSON.generate(data: [later, row]))
      rows = sfdp.fetch('testnet')
      expect(rows.map { |r| r['epoch'] }).to eq([1120, 1121])
      expect(rows.first.keys).not_to include('cluster', 'inherited_from_prev_epoch')
    end

    it 'raises on an HTTP error, an empty list or a non-JSON body' do
      stub_request(:get, /sfdp/).to_return({ status: 502 }, { body: '{"data":[]}' }, { body: '<html>' })
      expect { sfdp.fetch('mainnet') }.to raise_error(described_class::Error, /HTTP 502/)
      expect { sfdp.fetch('mainnet') }.to raise_error(described_class::Error, /no epochs/)
      expect { sfdp.fetch('mainnet') }.to raise_error(described_class::Error, /not answer with JSON/)
    end

    it 'turns a connection failure into an Error' do
      stub_request(:get, /sfdp/).to_timeout
      expect { sfdp.fetch('mainnet') }.to raise_error(described_class::Error, /api.solana.org/)
    end
  end

  describe '.client' do
    {
      '4.5.1' => 'agave', '5.0.0-alpha.1' => 'agave', '2.3.8' => 'agave',
      '26.12.0' => 'firedancer', '27.1.0' => 'firedancer', '0.9.3' => 'frankendancer', 'unknown' => nil
    }.each do |version, client|
      it("reads #{version} as #{client.inspect}") { expect(described_class.client(version)).to eq(client) }
    end
  end

  describe '.problem' do
    let(:requirement) { described_class.requirement(row) }

    {
      '4.5.1' => nil,
      '4.5.2' => nil,
      '4.5.0' => 'agave 4.5.0 is below the minimum 4.5.1',
      '4.5.1-beta.1' => 'agave 4.5.1-beta.1 is below the minimum 4.5.1',
      '26.12.0' => nil,
      '26.11.4' => 'firedancer 26.11.4 is below the minimum 26.12.0',
      '0.9.3' => 'frankendancer 0.9.3: client not allowed',
      'v4' => 'version "v4" is not one SFDP recognises'
    }.each do |version, problem|
      it("finds #{problem.inspect} for #{version}") { expect(described_class.problem(version, requirement)).to eq(problem) }
    end

    it 'applies a maximum when one is set' do
      capped = described_class.requirement(row.merge('agave_max_version' => '4.5.9'))
      expect(described_class.problem('4.6.0', capped)).to eq('agave 4.6.0 is above the maximum 4.5.9')
    end
  end
end
