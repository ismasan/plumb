# frozen_string_literal: true

require 'spec_helper'

module PartialEncodingSpecTypes
  class Address < Types::Data
    attribute :street, Types::String
    attribute :number, Types::Integer
  end

  class Office < Address
    attribute :floor, Types::Integer
  end

  class Bank < Types::Data
    attribute :iban, Types::String
    attribute :opened, Types::Date
  end

  class Point < Types::Data
    attribute :lat, Types::Integer
    attribute :lng, Types::Integer
  end

  class Money < Types::Data
    attribute :cents, Types::Integer
    attribute :currency, Types::String
  end

  class PointEncoder < Plumb::Encoder[Types::Hash[x: Types::Integer, y: Types::Integer] => Point]
    def encode(point) = { x: point.lat, y: point.lng }
    def decode(hash) = Point.new(lat: hash[:x], lng: hash[:y])
  end

  class MoneyEncoder < Plumb::Encoder[Types::String => Money]
    def encode(money) = "#{money.cents / 100} #{money.currency}"
    def decode(str) = Money.new(cents: str.to_i * 100, currency: str.split.last)
  end

  class FormsCodec < Plumb::Codec::Forms
    encoder PointEncoder
    encoder MoneyEncoder
  end

  class Person < Types::Data
    attribute :name, Types::String.present
    attribute :age, Types::Integer
    attribute :level, Types::Integer.default(1)
    attribute? :born, Types::Date.nullable
    attribute? :address, Address
  end

  RSpec.describe 'Plumb::Codec.partial_encoder' do
    # Encode a struct with a missing :required attribute, and a :field of the type
    def encode_field(type, value)
      struct = Types::Data[required: Types::String, field: type]
      result = FormsCodec.partial_encoder(struct).resolve(struct.new(field: value))
      expect(result.valid?).to be false
      result.value.fetch('field')
    end

    let(:encoder) { FormsCodec.partial_encoder(Person) }

    it 'encodes valid instances like the full encoder' do
      person = Person.new(name: 'Joe', age: 20, born: Date.new(2000, 1, 2), address: { street: 'Main', number: 3 })
      full = (Person >> FormsCodec).resolve(person)
      result = encoder.resolve(person)

      expect(result.valid?).to be true
      expect(result.value).to eq full.value
      expect(result.value).to eq(
        'name' => 'Joe', 'age' => '20', 'level' => '1', 'born' => '2000-01-02',
        'address' => { 'street' => 'Main', 'number' => '3' }
      )
    end

    it 'encodes what is set, in an invalid result with the errors of the struct' do
      person = Person.new(name: 'Joe', address: { street: 'Main' })
      result = encoder.resolve(person)

      expect(result.valid?).to be false
      expect(result.value).to eq('name' => 'Joe', 'level' => '1', 'address' => { 'street' => 'Main' })
      expect(result.errors).to eq person.errors
      expect(result.errors.keys).to eq %i[age address]
      expect { encoder.parse(person) }.to raise_error(Plumb::ParseError)
    end

    it 'keeps values that can not be encoded' do
      result = encoder.resolve(Person.new(name: '', age: 'abc', born: nil))
      expect(result.value).to eq('name' => '', 'age' => 'abc', 'level' => '1', 'born' => '')
    end

    it 'encodes a blank struct' do
      struct = Types::Data[name: Types::String]
      expect(FormsCodec.partial_encoder(struct).resolve(struct.new).value).to eq({})
    end

    it 'encodes structs made invalid by steps' do
      klass = Class.new(Types::Data) do
        attribute :from, Types::Integer
        attribute :to, Types::Integer
      end
      before = Class.new(klass) { before { |r| r.invalid(errors: 'nope') } }
      after = Class.new(klass) { after { |r| r.invalid(errors: 'nope') } }

      [before, after].each do |struct|
        result = FormsCodec.partial_encoder(struct).resolve(struct.new(from: 1, to: 2))
        expect(result.valid?).to be false
        expect(result.value).to eq('from' => '1', 'to' => '2')
        expect(result.errors).to eq(base: 'nope')
      end
    end

    it 'takes instances of subclasses, with the attributes of the declared struct' do
      partial = FormsCodec.partial_encoder(Address)
      expect(partial.resolve(Office.new(number: 1, floor: 2)).value).to eq('number' => '1')
      expect(partial.resolve(Office.new(street: 'a', number: 1, floor: 2)).value).to eq('street' => 'a', 'number' => '1')
    end

    it 'does not encode anything else' do
      partial = FormsCodec.partial_encoder(Address)
      [nil, 'a', { street: 'a' }, Bank.new(iban: 'a')].each do |value|
        result = partial.resolve(value)
        expect(result.valid?).to be false
        expect(result.value).not_to eq('street' => 'a')
      end
    end

    it 'takes structs defined with Plumb::Attributes' do
      klass = Class.new do
        include Plumb::Attributes
        attribute :name, Types::String
        attribute :age, Types::Integer
      end
      expect(FormsCodec.partial_encoder(klass).resolve(klass.new(age: 1)).value).to eq('age' => '1')
    end

    it 'raises if the type is not a struct' do
      expect { FormsCodec.partial_encoder(Types::Hash[name: String]) }.to raise_error(ArgumentError, /struct class/)
    end

    it 'does not change the full encoder' do
      struct = Person.new(name: 'Joe')
      encoder
      expect((Person >> FormsCodec).resolve(struct).value).to be struct
    end

    describe 'nested in other types' do
      let(:half) { { number: 1 } }
      let(:encoded) { { 'number' => '1' } }

      it 'encodes structs in containers' do
        full = { street: 'a', number: 2 }
        expect(encode_field(Types::Array[Address], [half, full]))
          .to eq([encoded, { 'street' => 'a', 'number' => '2' }])
        expect(encode_field(Types::Hash[a: Address], { a: half })).to eq('a' => encoded)
        expect(encode_field(Types::Array[Types::Hash[a: Address]], [{ a: half }])).to eq(['a' => encoded])
        expect(encode_field(Types::Hash[Types::String, Address], { 'a' => Address.new(half) })).to eq('a' => encoded)
        expect(encode_field(Types::Tuple[Types::Integer, Address], [1, Address.new(half)])).to eq(['1', encoded])
      end

      it 'encodes structs next to values that can not be encoded' do
        address = Address.new(half)
        expect(encode_field(Types::Tuple[Types::Integer, Address], ['x', address])).to eq(['x', encoded])
        expect(encode_field(Types::Hash[Types::String, Address | Types::Integer], { 'a' => address, 'b' => 'x' }))
          .to eq('a' => encoded, 'b' => 'x')
        expect(encode_field(Types::Hash[a: Address, b: Types::Integer].nullable, { a: address, b: 'x' }))
          .to eq('a' => encoded, 'b' => 'x')
        expect(encode_field(Types::Array[Address | Types::Integer].nullable, [address, 'x'])).to eq([encoded, 'x'])
      end

      it 'encodes structs in wrapped types' do
        expect(encode_field(Address.nullable, half)).to eq encoded
        expect(encode_field((Types::Nil | Address).metadata(title: 'a'), half)).to eq encoded
        expect(encode_field(Types::Array[Address].metadata(title: 'a').default([].freeze), [half])).to eq [encoded]
        expect(encode_field(Types::Any.defer { Address }, Address.new(half))).to eq encoded
      end

      it 'picks the branch of a union by the class of the struct' do
        address = Address.new(half)
        bank = Bank.new(opened: Date.new(2024, 1, 1))
        [Address | Bank, Bank | Address, Types::Nil | Bank | Address | Types::Integer].each do |union|
          expect(encode_field(union, address)).to eq encoded
          expect(encode_field(union, bank)).to eq('opened' => '2024-01-01')
        end
      end

      it 'keeps the values of the branch that encoded the most' do
        union = Types::Hash[a: Types::Integer] | Types::Hash[b: Types::Integer]
        expect(encode_field(union, { b: 'x' })).to eq('b' => 'x')
        expect(encode_field(Types::Integer | Types::Date, 'x')).to eq 'x'
      end
    end

    describe 'custom encoders for structs' do
      it 'calls them with the invalid instance' do
        expect(encode_field(Point, { lat: 1, lng: 'x' })).to eq('x' => '1', 'y' => 'x')
        expect(encode_field(Money, { cents: 500 })).to eq '5 '
        expect(encode_field(Money.where(currency: 'GBP'), Money.new(cents: 500))).to eq '5 '
        expect(encode_field(Types::Array[Money], [{ cents: 500 }])).to eq ['5 ']
        expect(FormsCodec.partial_encoder(Money).resolve(Money.new(cents: 500)).value).to eq '5 '
      end

      it 'returns an invalid result, with the struct as it is, if they raise' do
        money = Money.new(currency: 'GBP')
        result = FormsCodec.partial_encoder(Money).resolve(money)
        expect(result.valid?).to be false
        expect(result.value).to be money
        expect(result.errors).to match(/MoneyEncoder#encode failed/)

        expect(encode_field(Money, money)).to be money
        expect(encode_field(Types::Array[Money], [money, { cents: 500 }])).to eq [money, '5 ']
      end
    end
  end
end
