# frozen_string_literal: true

require 'spec_helper'

# Typed hash keys and the `_` catch-all (replacing HashClass#inclusive). See
# lib/plumb/key.rb and HashClass#call / #&.
RSpec.describe 'typed hash keys and the `_` catch-all' do
  module KTypes
    include Plumb::Types
  end

  describe 'catch-all value semantics' do
    it '`_: Any` keeps undeclared keys unchanged' do
      t = KTypes::Hash[a: KTypes::String, _: KTypes::Any]
      assert_result(t.resolve({ a: 'x', b: 1, c: [1, 2] }), { a: 'x', b: 1, c: [1, 2] }, true)
    end

    it '`_: T` validates undeclared values against T' do
      t = KTypes::Hash[a: KTypes::String, _: KTypes::Integer]
      assert_result(t.resolve({ a: 'x', b: 1 }), { a: 'x', b: 1 }, true)
      expect(t.resolve({ a: 'x', b: 'nope' }).valid?).to be(false)
    end

    it 'coerces undeclared values through a coercing catch-all' do
      t = KTypes::Hash[a: KTypes::String, _: KTypes::Lax::Integer]
      assert_result(t.resolve({ a: 'x', b: '10' }), { a: 'x', b: 10 }, true)
    end

    it 'still validates declared keys' do
      t = KTypes::Hash[a: KTypes::String, _: KTypes::Any]
      expect(t.resolve({ a: 1, b: 2 }).valid?).to be(false)
    end
  end

  describe 'drop default (no catch-all)' do
    it 'drops undeclared keys silently' do
      assert_result(KTypes::Hash[a: KTypes::String].resolve({ a: 'x', b: 1 }), { a: 'x' }, true)
    end
  end

  describe 'string and typed keys' do
    it 'supports String literal keys' do
      t = KTypes::Hash['name' => KTypes::String]
      assert_result(t.resolve({ 'name' => 'x' }), { 'name' => 'x' }, true)
    end

    it 'supports a pattern/type key + catch-all' do
      t = KTypes::Hash[KTypes::String[/^id_/] => KTypes::Integer, _: KTypes::Any]
      assert_result(t.resolve({ 'id_a' => 1, 'other' => 'y' }), { 'id_a' => 1, 'other' => 'y' }, true)
      expect(t.resolve({ 'id_a' => 'no' }).valid?).to be(false)
    end
  end

  describe 'resolving matcher keys' do
    it 'emits the key as a coercing matcher key resolves it' do
      t = KTypes::Hash[a: KTypes::String, KTypes::Lax::Symbol => KTypes::Integer]
      assert_result(t.resolve({ a: 'x', 'b' => 1, c: 2 }), { a: 'x', b: 1, c: 2 }, true)
    end

    it 'reports errors under the resolved key' do
      t = KTypes::Hash[KTypes::Lax::Symbol => KTypes::Integer]
      expect(t.resolve({ 'b' => 'nope' }).errors.keys).to eq([:b])
    end

    it 'tries each matcher key in order, dropping keys none match' do
      t = KTypes::Hash[KTypes::String[/^id_/] => KTypes::Integer, KTypes::Lax::Symbol => KTypes::String]
      assert_result(t.resolve({ 'id_a' => 1, 'b' => 'x', 1 => 'y' }), { 'id_a' => 1, b: 'x' }, true)
    end

    it 'lets literal keys win a collision' do
      t = KTypes::Hash[a: KTypes::Integer, KTypes::Lax::Symbol => KTypes::String]
      assert_result(t.resolve({ 'a' => 'x', a: 1 }), { a: 1 }, true)
      expect(t.resolve({ 'a' => 'x' }).valid?).to be(false) # `'a'` cannot stand in for required `:a`
    end

    it 'keeps the first of two input keys resolving to the same key' do
      t = KTypes::Hash[KTypes::Lax::Symbol => KTypes::String]
      assert_result(t.resolve({ 'b' => 'x', b: 'y' }), { b: 'x' }, true)
    end

    it 'matches a Plumb type itself as a literal key via Types::Value' do
      t = KTypes::Hash[KTypes::Value[KTypes::Symbol] => KTypes::Integer]
      assert_result(t.resolve({ KTypes::Symbol => 1, foo: 2 }), { KTypes::Symbol => 1 }, true)
    end

    it 'resolves matcher keys in #filtered' do
      t = KTypes::Hash[KTypes::Lax::Symbol => KTypes::Integer].filtered
      assert_result(t.resolve({ 'b' => 1, 'c' => 'nope' }), { b: 1 }, true)
    end
  end

  describe 'key types in #accepted_type / #output_type' do
    let(:t) { KTypes::Hash[KTypes::Lax::Symbol => KTypes::String] }

    it 'accepts what the key type accepts' do
      expect(Plumb::Subtyping.accepted_type(t)).to eq(KTypes::Hash[(KTypes::Symbol | KTypes::String) => KTypes::String])
    end

    it 'collapses branches that convert to the same type' do
      expect(Plumb::Subtyping.resolved_output(KTypes::Lax::Symbol)).to eq(KTypes::Symbol)
      decoded = Plumb::Codec::JSON >> KTypes::Hash[KTypes::Symbol => KTypes::String]
      expect(decoded.output_type.matcher_fields.keys.first.matcher).to eq(KTypes::Symbol)
    end

    it 'outputs what the key type outputs' do
      key_type = Plumb::Subtyping.resolved_output(t).matcher_fields.keys.first.matcher
      expect(Plumb::Subtyping.subtype?(key_type, KTypes::Symbol)).to be(true)
      expect(Plumb::Subtyping.subtype?(key_type, KTypes::String)).to be(false)
    end
  end

  describe 'unreachable key types' do
    it 'raises when an earlier key type covers a later one' do
      expect { KTypes::Hash[_: KTypes::Any, KTypes::String[/^id_/] => KTypes::Integer] }
        .to raise_error(Plumb::TypeError, /unreachable key type/)
    end

    it 'compares the keys each type accepts, not what it outputs' do
      expect { KTypes::Hash[KTypes::Lax::Symbol => KTypes::Any, KTypes::String => KTypes::Any] }
        .to raise_error(Plumb::TypeError, /unreachable key type/)
    end

    it 'allows a narrower key type before a wider one' do
      expect { KTypes::Hash[KTypes::String[/^id_/] => KTypes::Integer, _: KTypes::Any] }.not_to raise_error
    end

    it 'allows key types that only partly overlap' do
      expect { KTypes::Hash[KTypes::String[/a/] => KTypes::Integer, KTypes::String[/b/] => KTypes::String] }
        .not_to raise_error
    end

    it 'checks nested schema literals' do
      expect { KTypes::Hash[a: { _: KTypes::Any, KTypes::String => KTypes::Integer }] }
        .to raise_error(Plumb::TypeError, /unreachable key type/)
    end

    describe '#+' do
      it 'tries the right side key types first' do
        base = KTypes::Hash[id: KTypes::String, _: KTypes::Any]
        t = base + KTypes::Hash[KTypes::String[/^id_/] => KTypes::Integer]
        expect(t.resolve({ id: 'x', 'id_a' => 'nope' }).valid?).to be(false)
        expect(base + { KTypes::String[/^id_/] => KTypes::Integer }).to eq(t)
      end

      it 'raises when the right side covers a left key type' do
        base = KTypes::Hash[KTypes::String[/^id_/] => KTypes::Integer]
        expect { base + KTypes::Hash[_: KTypes::Any] }.to raise_error(Plumb::TypeError, /unreachable key type/)
      end
    end

    it 'extends with #[] like #+' do
      base = KTypes::Hash[_: KTypes::Any]
      t = base[KTypes::String[/^id_/] => KTypes::Integer]
      expect(t.resolve({ 'id_a' => 'nope' }).valid?).to be(false)
    end
  end

  describe 'through a codec' do
    let(:codec) { Class.new(Plumb::Codec::JSON) { noop KTypes::Any } }

    it 'decodes a Symbol matcher key from its wire name' do
      t = KTypes::Hash[number: KTypes::Integer, KTypes::Symbol => KTypes::Any]
      expect((codec >> t).parse({ 'number' => 1, 'foo' => 'bar' })).to eq({ number: 1, foo: 'bar' })
    end

    it 'still accepts already-decoded keys' do
      t = KTypes::Hash[KTypes::Symbol => KTypes::Any]
      expect((codec >> t).parse({ foo: 'bar' })).to eq({ foo: 'bar' })
    end

    it 'encodes a Symbol matcher key to its wire name' do
      t = KTypes::Hash[number: KTypes::Integer, KTypes::Symbol => KTypes::Any]
      expect((t >> codec).parse({ number: 1, foo: 'bar' })).to eq({ 'number' => 1, 'foo' => 'bar' })
    end

    it 'round-trips' do
      t = KTypes::Hash[number: KTypes::Integer, KTypes::Symbol => KTypes::String]
      data = { number: 10, foo: 'bar' }
      expect((codec >> t).parse((t >> codec).parse(data))).to eq(data)
    end

    it 'keeps `_` keys as they come' do
      t = KTypes::Hash[number: KTypes::Integer, _: KTypes::Any]
      expect((codec >> t).parse({ 'number' => 1, 'foo' => 'bar' })).to eq({ number: 1, 'foo' => 'bar' })
    end
  end

  describe 'intersection (#&)' do
    it 'admits the other side keys through a catch-all' do
      a = KTypes::Hash[a: KTypes::String, _: KTypes::Any]
      b = KTypes::Hash[a: KTypes::String, b: KTypes::Integer]
      expect(a & b).to eq(KTypes::Hash[a: KTypes::String, b: KTypes::Integer])
    end

    it 'meets two catch-alls' do
      a = KTypes::Hash[_: KTypes::Integer]
      b = KTypes::Hash[_: KTypes::Integer[0..10]]
      expect(a & b).to eq(KTypes::Hash[_: KTypes::Integer[0..10]])
    end

    it 'meets key types pairwise' do
      a = KTypes::Hash[KTypes::Symbol => KTypes::String]
      b = KTypes::Hash[KTypes::Symbol => KTypes::String[/x/], KTypes::String => KTypes::Integer]
      expect(a & b).to eq(KTypes::Hash[KTypes::Symbol => KTypes::String[/x/]])
    end

    it 'is Never when key types are disjoint' do
      expect(KTypes::Hash[KTypes::Symbol => KTypes::String] & KTypes::Hash[KTypes::String => KTypes::String])
        .to eq(KTypes::Never)
    end

    it 'meets a literal key with the first key type that claims it' do
      a = KTypes::Hash[KTypes::String[/^id_/] => KTypes::Integer, _: KTypes::Any]
      b = KTypes::Hash['id_a' => KTypes::Numeric, 'other' => KTypes::String]
      expect(a & b).to eq(KTypes::Hash['id_a' => KTypes::Integer, 'other' => KTypes::String])
    end

    it 'is Never for two closed schemas that share no keys' do
      expect(KTypes::Hash[a: KTypes::Integer] & KTypes::Hash[b: KTypes::String]).to eq(KTypes::Never)
    end
  end

  describe 'subtyping / composition' do
    it 'a closed Hash is a subtype of an open (catch-all Any) Hash' do
      expect(KTypes::Hash[a: KTypes::String, name: KTypes::Integer] <= KTypes::Hash[a: KTypes::String, _: KTypes::Any])
        .to be(true)
    end

    describe 'between key types' do
      it 'is reflexive' do
        expect(KTypes::Hash[KTypes::Symbol => KTypes::String] <= KTypes::Hash[KTypes::Symbol => KTypes::String])
          .to be(true)
      end

      it 'is covariant in values' do
        narrow = KTypes::Hash[KTypes::Symbol => KTypes::String[/x/]]
        wide = KTypes::Hash[KTypes::Symbol => KTypes::String]
        expect(narrow <= wide).to be(true)
        expect(wide <= narrow).to be(false)
      end

      it 'holds when every key type of the other only matches keys self claims' do
        claims = KTypes::Hash[KTypes::Symbol => KTypes::String]
        expect(claims <= KTypes::Hash[KTypes::Symbol[:a, :b] => KTypes::String]).to be(true)
        # unclaimed keys of an open schema may hold anything
        expect(KTypes::Hash[KTypes::Symbol[:a, :b] => KTypes::String] <= claims).to be(false)
        expect(claims <= KTypes::Hash[KTypes::Symbol => KTypes::String, KTypes::String => KTypes::String])
          .to be(false)
      end

      it 'checks a catch-all against the other key types' do
        expect(KTypes::Hash[_: KTypes::Integer] <= KTypes::Hash[KTypes::Symbol => KTypes::Integer]).to be(true)
        expect(KTypes::Hash[_: KTypes::String] <= KTypes::Hash[KTypes::Symbol => KTypes::Integer]).to be(false)
      end

      it 'ignores key types that cannot overlap' do
        closed = KTypes::Hash[KTypes::Symbol => KTypes::Integer, _: KTypes::Never]
        expect(closed <= KTypes::Hash[KTypes::Symbol => KTypes::Integer, KTypes::String => KTypes::String])
          .to be(true)
      end
    end

    it 'an open (catch-all Any) Hash is NOT a subtype of a Symbol-keyed HashMap' do
      expect do
        KTypes::Hash[name: KTypes::Integer, _: KTypes::Any] >> KTypes::Hash[KTypes::Symbol, KTypes::Integer]
      end.to raise_error(Plumb::TypeError)
    end

    it 'a HashMap only answers to fields whose keys it may produce' do
      map = KTypes::Hash[KTypes::Symbol, KTypes::Integer]
      expect(map <= KTypes::Hash[KTypes::Symbol => KTypes::Integer, KTypes::String => KTypes::String]).to be(true)
      expect(map <= KTypes::Hash[name?: KTypes::Integer, 'x?' => KTypes::String]).to be(true)
      expect(map <= KTypes::Hash[name?: KTypes::String]).to be(false)
      expect(map <= KTypes::Hash[KTypes::Symbol => KTypes::String]).to be(false)
    end

    it 'a HashMap is a subtype of an open catch-all-only Hash when values fit' do
      expect(KTypes::Hash[KTypes::Symbol, KTypes::Integer] <= KTypes::Hash[_: KTypes::Numeric]).to be(true)
      expect(KTypes::Hash[KTypes::Symbol, KTypes::Numeric] <= KTypes::Hash[_: KTypes::Integer]).to be(false)
    end
  end

  describe 'JSON Schema' do
    it 'renders `_: T` as additionalProperties' do
      schema = KTypes::Hash[a: KTypes::String, _: KTypes::Integer].to_json_schema
      expect(schema['properties']).to eq({ 'a' => { 'type' => 'string' } })
      expect(schema['required']).to eq(['a'])
      expect(schema['additionalProperties']).to eq({ 'type' => 'integer' })
    end

    it 'renders `_: Any` as an open additionalProperties' do
      expect(KTypes::Hash[a: KTypes::String, _: KTypes::Any].to_json_schema['additionalProperties']).to eq({})
    end

    it 'renders a pattern key as patternProperties' do
      schema = KTypes::Hash[KTypes::String[/^id_/] => KTypes::Integer].to_json_schema
      expect(schema['patternProperties']).to eq({ '^id_' => { 'type' => 'integer' } })
    end
  end

  describe 'inspect' do
    it 'renders the catch-all as `_`' do
      expect(KTypes::Hash[a: KTypes::String, _: KTypes::Any].inspect).to include('_: ')
    end
  end
end
