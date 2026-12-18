# frozen_string_literal: true

module Solana::Ruby::Watchtower
  module Stores
    # Lets monitors for several validators share one store (one table, say):
    # each key is saved as "<prefix>:<key>", and states come back under their
    # own key, so alerts and checks never see the prefix.
    class PrefixedStore
      def initialize(store, prefix)
        @store  = store
        @prefix = "#{prefix}:"
      end

      def fetch(key)
        state = @store.fetch("#{@prefix}#{key}")
        state.key = key.to_s
        state
      end

      def save(state)
        @store.save(CheckState.from_h(state.to_h.merge(key: "#{@prefix}#{state.key}")))
      end

      def all
        @store.all.select { |s| s.key.start_with?(@prefix) }.each { |s| s.key = s.key.delete_prefix(@prefix) }
      end
    end
  end
end
