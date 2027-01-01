# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'legion/workflow/adoption_receipt'

RSpec.describe Legion::Workflow::AdoptionReceipt do
  let(:detail_fixture) { File.expand_path('../../fixtures/workflow/gaia_review_receipt_detail.txt', __dir__) }

  it 'parses the saved Formatter install detail without evaluating it' do
    receipt = described_class.load_detail_file(path: detail_fixture)

    expect(receipt).to include(success: true, chain_id: 2, relationship_ids: [41], active: true,
                               definition_digest: '18a929454806409d457f9ee110ec719bfd79f485af0c0e9b1884f63e3a5d968d',
                               revision: 'a4e25ba608a99783019e04d4721919b8a863649c27768d37c7af38ecc4a2adbe')
    expect(receipt[:adopted_before]).to contain_exactly(include(
                                                          before: include(id: 41, chain_id: nil, active: false, relationship_type: 'synapse_review',
                                                                          options: '{"after_task_id":0}'),
                                                          after:  include(id: 41, chain_id: 2, active: true, relationship_type: 'chain',
                                                                          options: '{"after_task_id":1559}')
                                                        ))
  end

  it 'rejects an executable or malformed literal without evaluating it' do
    Dir.mktmpdir do |directory|
      detail = File.join(directory, 'detail.txt')
      File.write(detail, <<~DETAIL)
        chain_id         : 2
        relationship_id  : 41
        definition_digest: #{'a' * 64}
        receipt          : {success: Kernel.system("unexpected")}
      DETAIL

      expect { described_class.load_detail_file(path: detail) }
        .to raise_error(described_class::Error, /unsupported literal/)
    end
  end

  it 'rejects ambiguous receipt detail and writes a new mode 0600 JSON export only after parsing' do
    receipt = described_class.load_detail_file(path: detail_fixture)
    Dir.mktmpdir do |directory|
      ambiguous = File.join(directory, 'ambiguous.txt')
      File.write(ambiguous, "#{File.read(detail_fixture)}\n#{File.read(detail_fixture)}")
      expect { described_class.load_detail_file(path: ambiguous) }
        .to raise_error(described_class::Error, /exactly one bounded receipt literal/)

      output = File.join(directory, 'receipt.json')
      expect(described_class.write_json_file(path: output, receipt: receipt)).to eq(output)
      expect(File.stat(output).mode & 0o777).to eq(0o600)
      expect(Legion::JSON.load(File.read(output))).to eq(receipt)
      expect { described_class.write_json_file(path: output, receipt: receipt) }
        .to raise_error(described_class::Error, /already exists/)
    end
  end
end
