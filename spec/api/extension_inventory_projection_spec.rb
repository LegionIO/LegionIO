# frozen_string_literal: true

require 'spec_helper'
require 'legion/api'

RSpec.describe 'Extension handle API inventory projection' do
  it 'keeps legacy runner names while retaining built metadata only on the native handle' do
    registry = Legion::Extensions::HandleRegistry.new
    handle = registry.register('lex-example', runners: ['Checks'], runner_entries: [
                                 { runner_module: Module.new, runner_class: 'Example::Runners::Checks',
                                   source: { path: 'local-only-source.rb' }, class_methods: {} }
                               ])

    projection = Legion::API::Routes::Extensions.serialize_handle(handle)
    expect(projection[:owned_runners]).to eq(['Checks'])
    expect(projection).not_to have_key(:runner_entries)
    expect(Legion::JSON.dump(projection)).not_to include('local-only-source.rb', '#<Module', 'runner_module')
    expect(handle.runner_entries.first).to be_frozen
    expect(registry.snapshot[:handles].first.runner_entries).to be_frozen
  end
end
