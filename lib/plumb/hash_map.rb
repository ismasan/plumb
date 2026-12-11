# frozen_string_literal: true

require 'plumb/composable'

module Plumb
  class HashMap
    include Composable
    include CovariantFusion

    attr_reader :children

    def initialize(key_type, value_type)
      @key_type = key_type
      @value_type = value_type
      @children = [key_type, value_type].freeze
      freeze
    end

    # A HashMap is a Hash, so it is a subtype of the "any Hash" top — an
    # empty-schema HashClass like Types::Hash — or of an open catch-all-only
    # HashClass with only optional literal keys, when its value type fits every
    # field whose key the map's key type may produce. It is NOT a subtype of a
    # HashClass that requires specific keys a map doesn't guarantee. Against another HashMap
    # it is covariant in key and value types (handled by the default #subtype_of?).
    def subtype_of?(other)
      if other.is_a?(HashClass)
        return true if other._schema.empty?

        # Maps constrain every value but do not guarantee any named key is present.
        return false if other.literal_fields.any? { |k, _| !k.optional? }

        # Only fields whose keys this map's key type may produce constrain its values.
        return other._schema.all? do |key, field|
          !key_overlaps?(key) || Plumb::Subtyping.subtype?(@value_type, field)
        end
      end

      super
    end

    # A map whose key and value types both admit Any is the "any Hash" type, so it
    # claims anything whose base types are all Hashes (eg. `transform(::Hash)`).
    def supertype_of?(other)
      return false unless children.all? { |c| Plumb::Subtyping.subtype?(Types::Any, c) }

      bases = Plumb.resolve_base_types(other)
      bases.any? && bases.all? { |k| k.is_a?(::Class) && k <= ::Hash }
    end

    # A HashMap re-maps each key and value through its key/value types, so it
    # preserves the value only when both do (a coercing key or value would change
    # the hash).
    def value_preserving? = children.all? { |c| Plumb::Subtyping.value_preserving?(c) }

    # Rebuild around new children (see Plumb::Subtyping.map_children).
    # self.class (not HashMap) preserves FilteredHashMap's leniency.
    def with_children(children) = self.class.new(children[0], children[1])

    # As a consumer, a HashMap accepts keys/values relaxed to what its key and
    # value types accept (see HashClass#accepted_type).
    def accepted_type = Plumb::Subtyping.map_children(self) { |c| Plumb::Subtyping.accepted_type(c) }

    # The value you GET after re-mapping each key/value: both resolved to what
    # they produce (mirror of #accepted_type).
    def output_type = Plumb::Subtyping.map_children(self) { |c| Plumb::Subtyping.resolved_output(c) }

    # Can this map's key type produce `key` (a HashClass Key)?
    private def key_overlaps?(key)
      return @key_type === key.to_key if key.literal?

      !(@key_type & key.matcher).is_a?(NeverClass)
    end

    def call(result)
      return result.invalid!(errors: 'must be a Hash') unless result.value.is_a?(::Hash)

      errors = {}

      parsed = result.value.each.with_object({}) do |(key, value), memo|
        key_r = @key_type.resolve(key)
        value_r = @value_type.resolve(value)
        errs = []
        errs << "key #{key_r.errors}" unless key_r.valid?
        errs << "value #{value_r.value.inspect} #{value_r.errors}" unless value_r.valid?
        errors[key] = errs unless errs.empty?
        memo[key_r.value] = value_r.value
      end

      errors.empty? ? result.valid!(parsed) : result.invalid!(errors:)
    end

    def filtered
      FilteredHashMap.new(@key_type, @value_type)
    end

    # Symbolize keys (via Types::SymbolizedHash), then validate against this map.
    # Only the key type is checked up front: a map whose keys can't be Symbols
    # (eg. `Hash[String, X]`) would reject every symbolized key.
    # @see HashClass#symbolized
    # @raise [Plumb::TypeError] when the key type doesn't accept Symbols.
    def symbolized
      unless Plumb::Subtyping.subtype?(Types::Symbol, Plumb::Subtyping.accepted_type(@key_type))
        raise Plumb::TypeError, "cannot symbolize #{inspect}: its key type doesn't accept Symbols"
      end

      Types::SymbolizedHash / self
    end

    private def _inspect = "HashMap[#{@key_type.inspect}, #{@value_type.inspect}]"

    # Same key/value types as a HashMap (so it inherits #initialize, #children
    # and the hash-family #subtype_of?), but filters out invalid entries instead
    # of rejecting the whole Hash.
    class FilteredHashMap < HashMap
      # Naming derives #node_name when Composable is *included* (on HashMap), so
      # the subclass would otherwise inherit :hash_map. Restore its own name so
      # visitors still dispatch to their :filtered_hash_map handlers.
      def node_name = :filtered_hash_map

      # A filtered map DROPS non-matching entries, so it changes the value
      # regardless of its key/value types — never value-preserving.
      def value_preserving? = false

      # A filtered map is lenient: it accepts ANY hash and drops non-matching
      # entries (it never rejects a Hash), so as a #>> consumer it accepts any
      # hash-like value — not itself. Without this, `Hash >> Hash[K, V].filtered`
      # would be flagged as an illegal narrowing.
      def accepted_type = Types::EachPair

      def call(result)
        result.invalid(errors: 'must be a Hash') unless result.value.is_a?(::Hash)

        hash = result.value.each.with_object({}) do |(key, value), memo|
          key_r = @key_type.resolve(key)
          value_r = @value_type.resolve(value)
          memo[key_r.value] = value_r.value if key_r.valid? && value_r.valid?
        end

        result.valid!(hash)
      end

      private def _inspect = "HashMap[#{@key_type.inspect}, #{@value_type.inspect}].filtered"
    end
  end
end
