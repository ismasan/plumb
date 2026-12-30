# frozen_string_literal: true

require 'spec_helper'

module Types
  class User < Types::Data
    class Company < Types::Data
      attribute :name, String
    end

    attribute :name, String
    attribute :age, Integer[18..]
    attribute :friend do
      attribute :name, String
      attribute :email, String[/.+@.+/]
    end
    attribute :company, Company
    attribute :books, Array.default([].freeze) do
      attribute :isbn, String
    end

    def book_count = books.size
  end

  class StaffMember < Types::Data
    attribute :name, String
    attribute :age, Lax::Integer[18..]
  end

  class Office < Types::Data
    attribute? :director, StaffMember
    attribute :staff, Array[StaffMember].default([].freeze)
  end

  class OfficeWithAddress < Office
    attribute :address do
      attribute :street, String.present
      attribute :city, String.present
    end
  end

  class DifferentClass
    include Plumb::Attributes
    attribute :name, String
    attribute :thing do
      attribute :name, String
    end
  end
end

RSpec.describe Types::Data do
  specify 'setting nested classes' do
    expect(Types::User::Friend).to be_a(Class)
    friend = Types::User::Friend.new(name: 'John', email: 'john@server.com')
    expect(friend.name).to eq 'John'
  end

  specify 'string attributes' do
    klass = Types::Data['brand' => String]
    instance = klass.new(brand: 'Acme')
    expect(instance.valid?).to be true
    expect(instance.brand).to eq 'Acme'
  end

  specify '.step is an alias of .before' do
    klass = Class.new(Types::Data) do
      step Types::SymbolizedHash
      attribute :name, String
      attribute :age, Integer
    end

    person = klass.new('name' => 'Joe', 'age' => 20)
    expect(person.valid?).to be true
    expect(person.name).to eq 'Joe'
    expect(person.age).to eq 20
    expect(person.to_h).to eq(name: 'Joe', age: 20)
  end

  describe 'invalid .before steps' do
    let(:calls) { [] }
    let(:period) do
      seen = calls
      Class.new(Types::Data) do
        before do |r|
          seen << r.value
          r.value[:from] > r.value[:to] ? r.invalid(errors: 'from must be <= to') : r
        end
        before do |r|
          seen << :second
          r
        end
        attribute :from, Integer, writer: true
        attribute :to, Integer
      end
    end
    let(:bad) { { from: 2, to: 1 } }

    it 'builds an invalid instance with the step errors, without running later steps' do
      instance = period.new(bad)
      expect(instance.valid?).to be false
      expect(instance.errors).to eq(base: 'from must be <= to')
      expect(instance.attributes).to eq bad
      expect(instance.inspect).to include('invalid')
      expect(calls).to eq [bad]
    end

    it 'returns an invalid result from .resolve, and raises from .parse' do
      result = period.resolve(bad)
      expect(result.valid?).to be false
      expect(result.value).to be_a(period)
      expect(result.errors).to eq(base: 'from must be <= to')
      expect { period.parse(bad) }.to raise_error(Plumb::ParseError, /from must be <= to/)
    end

    it 'runs steps once when valid' do
      expect(period.resolve(from: 1, to: 2).valid?).to be true
      expect(calls).to eq [{ from: 1, to: 2 }, :second]
    end

    it 'reports errors when nested, and falls through unions' do
      expect(Types::Hash[period:].resolve(period: bad).errors).to eq(period: { base: 'from must be <= to' })
      expect(Types::Array[period].resolve([bad]).errors).to eq(0 => { base: 'from must be <= to' })
      expect((period | Types::Hash).parse(bad)).to eq bad
    end

    it 'is invalid even if the step gives no errors' do
      klass = Class.new(Types::Data) do
        before(&:invalid)
        attribute :name, String
      end
      expect(klass.new(name: 'Joe').valid?).to be false
      expect(klass.resolve(name: 'Joe').valid?).to be false
    end

    it 'does not allow writing attributes, and leaves the input unfrozen' do
      instance = period.new(bad)
      expect { instance.from = 0 }.to raise_error(FrozenError)
      expect(instance.valid?).to be false
      expect(bad).not_to be_frozen
    end
  end

  describe '.after' do
    let(:calls) { [] }
    let(:period) do
      seen = calls
      Class.new(Types::Data) do
        after do |r|
          seen << r.value
          r.value[:from] > r.value[:to] ? r.invalid(errors: { from: 'must be <= to' }) : r
        end
        after { |r| r.value[:to] > 10 ? r.invalid(errors: 'too long') : r }
        attribute :from, Types::Lax::Integer, writer: true
        attribute :to, Types::Lax::Integer
      end
    end

    it 'runs once with coerced attributes, wherever it is declared' do
      expect(period.resolve(from: '1', to: '2', other: 1).valid?).to be true
      expect(calls).to eq [{ from: 1, to: 2 }]
    end

    it 'collects errors from all steps, with non-Hash ones under :base' do
      instance = period.new(from: '20', to: '11')
      expect(instance.valid?).to be false
      expect(instance.errors).to eq(from: 'must be <= to', base: 'too long')
      expect(instance.attributes).to eq(from: 20, to: 11)

      result = Types::Hash[period:].resolve(period: { from: '20', to: '11' })
      expect(result.errors).to eq(period: { from: 'must be <= to', base: 'too long' })
      expect { period.parse(from: '20', to: '11') }.to raise_error(Plumb::ParseError)
    end

    it 'is skipped if any attribute is invalid, reporting all attribute errors' do
      expect(period.new({}).errors.keys).to eq %i[from to]
      expect(calls).to be_empty
    end

    it 'keeps all errors for the same key' do
      klass = Class.new(Types::Data) do
        attribute :name, String
        after { |r| r.invalid(errors: 'one') }
        after { |r| r.invalid(errors: %w[two three]) }
        after { |r| r.invalid(errors: { name: { a: 1 } }) }
        after { |r| r.invalid(errors: { name: { b: 2 } }) }
      end
      expect(klass.new(name: 'Joe').errors).to eq(base: %w[one two three], name: { a: 1, b: 2 })
    end

    it 'is invalid even if the step gives no errors' do
      [nil, {}].each do |errors|
        klass = Class.new(Types::Data) do
          attribute :name, String
          after { |r| r.invalid(errors:) }
        end
        expect(klass.resolve(name: 'Joe').valid?).to be false
      end
    end

    it 'can change attributes, ignoring values from failed steps' do
      klass = Class.new(Types::Data) do
        attribute :name, String
        after { |r| r.valid(name: r.value[:name].upcase) }
        after { |r| r.invalid({ name: 'nope' }, errors: 'failed') }
        after { |r| r.valid(name: "#{r.value[:name]}!") }
      end
      expect(klass.new(name: 'Joe').name).to eq 'JOE!'
    end

    it 'accepts types and callable objects' do
      callable = Class.new { def call(result) = result.valid(result.value.merge(b: 2)) }.new
      klass = Class.new(Types::Data) do
        attribute :a, Integer
        attribute? :b, Integer
        after Types::Hash[a: Types::Integer[..10]]
        after callable
      end
      expect(klass.new(a: 1).to_h).to eq(a: 1, b: 2)
      expect(klass.new(a: 11).errors).to eq(a: 'Must be within ..10')
    end

    it 'merges returned values, keeping attributes that a Hash type leaves out' do
      klass = Class.new(Types::Data) do
        attribute :a, Integer
        attribute :b, Integer
        after Types::Hash[a: Types::Integer[..10]]
      end
      expect(klass.new(a: 1, b: 2).to_h).to eq(a: 1, b: 2)
    end

    it 'does not share the returned Hash with writers' do
      shared = { a: 5 }
      frozen = { a: 5 }.freeze
      [shared, frozen].each do |returned|
        klass = Class.new(Types::Data) do
          attribute :a, Integer, writer: true
          after { |r| r.valid(returned) }
        end
        instance = klass.new(a: 1)
        instance.a = 3
        expect(instance.a).to eq 3
        expect(returned).to eq(a: 5)
      end
    end

    it 'keeps invalid instances invalid when resolved again or nested' do
      bad = period.new(from: 2, to: 1)
      result = period.resolve(bad)
      expect(result.valid?).to be false
      expect(result.value).to be bad
      expect(result.errors).to eq(from: 'must be <= to')

      klass = period
      outer = Class.new(Types::Data) do
        attribute :name, String
        attribute :period, klass
      end
      copy = outer.new(name: 'a', period: { from: 2, to: 1 }).with(name: 'b')
      expect(copy.errors).to eq(period: { from: 'must be <= to' })
    end

    it 'runs again in #with' do
      expect(period.new(from: 1, to: 2).with(from: 3).errors).to eq(from: 'must be <= to')
    end

    it 'raises if a step returns a valid non-Hash' do
      klass = Class.new(Types::Data) do
        attribute :name, String
        after { |r| r.valid(1) }
      end
      expect { klass.new(name: 'Joe') }.to raise_error(ArgumentError, /after steps must return a Hash/)
    end

    it 'does not allow writing attributes if steps failed or were skipped' do
      [{ from: 2, to: 1 }, { from: 'nope', to: 1 }].each do |attrs|
        instance = period.new(attrs)
        expect { instance.from = 0 }.to raise_error(FrozenError)
        expect(instance.valid?).to be false
      end

      instance = period.new(from: 1, to: 3)
      instance.from = 2
      expect(instance.from).to eq 2
    end

    it 'is inherited, running after the child attributes and before its steps' do
      seen = []
      parent = Class.new(Types::Data) do
        attribute :a, Types::Lax::Integer
        after { |r| seen << [:parent, r.value]; r }
      end
      child = Class.new(parent) do
        attribute :b, Types::Lax::Integer
        after { |r| seen << [:child, r.value]; r }
      end
      child.new(a: '1', b: '2')
      expect(seen).to eq [[:parent, { a: 1, b: 2 }], [:child, { a: 1, b: 2 }]]

      seen.clear
      parent.new(a: '1')
      expect(seen).to eq [[:parent, { a: 1 }]]
    end
  end

  describe 'invalid instances in unions' do
    let(:address) { Types::Data[street: String, number: Integer] }
    let(:bank) { Types::Data[iban: String] }
    let(:loose) { Types::Data[iban?: String] }
    let(:bad) { address.new(number: 1) }

    it 'keeps the instance and its errors, instead of building another struct from it' do
      [
        address | bank,
        bank | address,
        address | loose,
        Types::Nil | address | loose,
        Types::Nil | (address | loose),
        address.nullable,
        (address | loose).metadata(title: 'a'),
        Types::Nil | Types::Integer | bank | address | loose
      ].each do |union|
        result = union.resolve(bad)
        expect(result.valid?).to be false
        expect(result.value).to be bad
        expect(result.errors).to eq bad.errors
      end
    end

    it 'keeps the instance in attributes, and when copied' do
      struct = Types::Data[name: String, place: address | loose]
      instance = struct.new(name: 'a', place: bad)
      expect(instance.place).to be bad
      expect(instance.errors).to eq(place: bad.errors)
      expect(instance.with(name: 'b').place).to be bad
    end

    it 'still tries every branch for valid instances and for hashes' do
      union = address | loose
      other = bank.new(iban: 'x')
      expect(union.parse(other)).to eq loose.new(iban: 'x')
      expect(union.parse(iban: 'x')).to eq loose.new(iban: 'x')
      expect(union.parse(address.new(street: 'a', number: 1))).to be_a(address)
    end
  end

  specify 'inheriting steps' do
    parent = Class.new(Types::Data) do
      step Types::SymbolizedHash
      attribute :name, String
    end
    child = Class.new(parent) do
      step do |r|
        data = r.value.transform_values(&:upcase)
        r.valid(data)
      end
      attribute :last_name, String
    end

    out = child.new('name' => 'Joe', 'last_name' => 'smith')
    expect(out.valid?).to be true
    expect(out.name).to eq 'JOE'
    expect(out.last_name).to eq 'SMITH'
  end

  specify 'valid' do
    user = Types::User.new(
      name: 'Jane',
      age: 20,
      friend: { name: 'John', email: 'john@server.com' },
      company: { name: 'Acme' },
      books: [{ isbn: '123' }]
    )
    expect(user.name).to eq 'Jane'
    expect(user.age).to eq 20
    expect(user.valid?).to be true
    expect(user.friend.name).to eq 'John'
    expect(user.friend.email).to eq 'john@server.com'
    expect(user.friend).to be_a(Types::User::Friend)
    expect(user.company.name).to eq 'Acme'
    expect(user.books.map(&:isbn)).to eq ['123']
    expect(user.book_count).to eq 1
    expect(user.books.first).to be_a(Types::User::Book)
  end

  specify 'invalid with non-hash value' do
    expect do
      Types::User.new(1)
    end.to raise_error(ArgumentError)
  end

  specify '#to_h' do
    user = Types::User.new(
      name: 'Jane',
      age: 20,
      friend: { name: 'John', email: 'john@server.com' },
      company: { name: 'Acme' },
      books: [{ isbn: '123' }]
    )
    expect(user.to_h).to eq(
      name: 'Jane',
      age: 20,
      friend: { name: 'John', email: 'john@server.com' },
      company: { name: 'Acme' },
      books: [{ isbn: '123' }]
    )
    nillable = Types::Data[foo: Types::String.nullable, count?: Integer]
    expect(nillable.new(foo: nil, count: 10).to_h).to eq(foo: nil, count: 10)
    expect(nillable.new(foo: nil).to_h).to eq(foo: nil)
  end

  specify '#to_h omits optional keys that were not given, and round-trips' do
    klass = Types::Data[name: String, age?: Types::Integer.nullable]
    absent = klass.new(name: 'Joe')
    given_nil = klass.new(name: 'Joe', age: nil)

    expect(absent.to_h).to eq(name: 'Joe')
    expect(given_nil.to_h).to eq(name: 'Joe', age: nil)
    expect(klass.new(absent.to_h)).to eq(absent)
    expect(klass.new(given_nil.to_h)).to eq(given_nil)
  end

  specify '#to_hash' do
    user = Types::User.new(
      name: 'Jane',
      age: 20,
      friend: { name: 'John', email: 'john@server.com' },
      company: { name: 'Acme' },
      books: [{ isbn: '123' }]
    )

    expect(user.to_hash).to eq(user.to_h)
  end

  describe '#==' do
    specify 'nested structs' do
      user1 = Types::User.new(
        name: 'Jane',
        age: 20,
        friend: { name: 'John', email: 'john@server.com' },
        company: { name: 'Acme' },
        books: [{ isbn: '123' }]
      )
      user2 = Types::User.new(
        name: 'Jane',
        age: 20,
        friend: { name: 'John', email: 'john@server.com' },
        company: { name: 'Acme' },
        books: [{ isbn: '123' }]
      )
      user3 = Types::User.new(
        name: 'Jane',
        age: 20,
        friend: { name: 'Phil', email: 'phil@server.com' },
        company: { name: 'Acme' },
        books: [{ isbn: '123' }]
      )

      expect(user1 == user2).to be true
      expect(user1 == user3).to be false
    end

    specify 'optional keys' do
      klass = Types::Data[foo?: Types::String.nullable, age: Integer]
      k1 = klass.new(age: 20, foo: nil)
      k2 = klass.new(age: 20)
      expect(k1 == k2).to be false
    end
  end

  describe 'pattern matching' do
    let(:user) do
      Types::User.new(
        name: 'Jane',
        age: 20,
        friend: { name: 'John', email: 'john@server.com' },
        company: { name: 'Acme' },
        books: [{ isbn: '123' }]
      )
    end

    specify '#deconstruct' do
      expect(user.deconstruct).to eq(['Jane', 20, { email: 'john@server.com', name: 'John' }, { name: 'Acme' },
                                      [{ isbn: '123' }]])
    end

    specify '#deconstruct_keys' do
      expect(user.deconstruct_keys(nil)).to eq(user.to_h)
    end
  end

  specify 'optional attributes' do
    office = Types::Office.new(staff: [])
    expect(office.valid?).to be true
    expect(office.director).to eq(nil)

    office = Types::Office.new(director: { name: 'Mr. Burns', age: 100 }, staff: [])
    expect(office.valid?).to be true
    expect(office.director).to eq(Types::StaffMember.new(name: 'Mr. Burns', age: 100))
  end

  specify 'Types::Array[Data].default()' do
    office = Types::Office.new(staff: [{ name: 'Jane', age: '20' }])
    office2 = Types::Office.new
    expect(office.valid?).to be true
    expect(office.staff.first.name).to eq 'Jane'
    expect(office.staff.first.age).to eq 20
    expect(office2.staff).to eq []
  end

  specify 'Types::Array[Data].default() with errors' do
    office = Types::Office.new(staff: [{ name: 'Jane' }])
    expect(office.valid?).to be false
    expect(office.staff.first.name).to eq 'Jane'
    expect(office.staff.first.valid?).to be(false)
    expect(office.staff.first.errors[:age]).not_to be_empty
  end

  specify 'shorthand typed array syntax' do
    klass = Class.new(Types::Data) do
      attribute :typed_array, [Integer]
      attribute :untyped_array, []
      attribute :data_array, [] do
        attribute :name, String
      end
    end

    thing = klass.new(typed_array: [1, 2, 3], untyped_array: [1, 'hello'], data_array: [{ name: 'foo' }])
    expect(thing.typed_array).to eq([1, 2, 3])
    expect(thing.untyped_array).to eq([1, 'hello'])
    expect(thing.data_array.map(&:name)).to eq(['foo'])
    expect(thing.valid?).to be(true)
    thing = klass.new(typed_array: [1, 2, '3'])
    expect(thing.valid?).to be(false)
  end

  specify 'invalid shorthard array with multiple elements' do
    expect do
      Class.new(Types::Data) do
        attribute :typed_array, [Integer, String]
      end
    end.to raise_error(ArgumentError)
  end

  specify 'invalid' do
    user = Types::User.new(
      name: 'Jane',
      age: 20,
      friend: { name: 'John', email: 'nope' }
    )
    expect(user.name).to eq 'Jane'
    expect(user.age).to eq 20
    expect(user.valid?).to be false
    expect(user.friend.name).to eq 'John'
    expect(user.friend.email).to eq 'nope'
    expect(user.errors[:friend][:email]).to eq('Must match /.+@.+/')
    expect(user.friend.errors[:email]).to eq('Must match /.+@.+/')
    expect(user.errors[:company]).to eq(['Must be a Hash of attributes'])
  end

  specify '#with' do
    user1 = Types::StaffMember.new(name: 'Jane', age: 20)
    user2 = user1.with(name: 'John')
    expect(user1.name).to eq 'Jane'
    expect(user1.age).to eq 20
    expect(user2.name).to eq 'John'
    expect(user2.age).to eq 20
  end

  specify 'inheritance' do
    office = Types::OfficeWithAddress.new(
      director: { name: 'Mr. Burns', age: 100 },
      staff: [{ name: 'Jane', age: 20 }],
      address: { street: '123 Main St', city: 'Springfield' }
    )
    expect(office.staff).to eq([Types::StaffMember.new(name: 'Jane', age: 20)])
    expect(office.address.street).to eq '123 Main St'
    expect(office.address.city).to eq 'Springfield'
    expect(office.director).to eq(Types::StaffMember.new(name: 'Mr. Burns', age: 100))
  end

  specify '.[]' do
    office_with_phone_klass = Types::Office[phone: String, kind?: String]
    office = office_with_phone_klass.new(
      director: { name: 'Mr. Burns', age: 100 },
      staff: [{ name: 'Jane', age: 20 }],
      phone: '555-1234'
    )
    expect(office.staff).to eq([Types::StaffMember.new(name: 'Jane', age: 20)])
    expect(office.phone).to eq '555-1234'
    expect(office.kind).to be(nil)
    office2 = office.with(kind: 'bar')
    expect(office2.kind).to eq 'bar'
  end

  describe 'Composable' do
    it 'is composable' do
      expect(Types::User).to be_a(Plumb::Composable)
    end

    specify '.resolve with hash attributes' do
      assert_result(
        Types::StaffMember.resolve(name: 'Jane', age: 20),
        Types::StaffMember.new(name: 'Jane', age: 20),
        true
      )
    end

    specify '.resolve with instance' do
      instance = Types::StaffMember.new(name: 'Jane', age: 20)

      assert_result(
        Types::StaffMember.resolve(instance),
        Types::StaffMember.new(name: 'Jane', age: 20),
        true
      )
    end

  end

  specify 'defining from Types::Hash' do
    hash = Types::Hash[name: String, age?: Integer]
    data = Types::Data[hash]
    instance = data.new(name: 'Joe')
    expect(instance.name).to eq('Joe')
    expect(instance.age).to be(nil)
  end

  specify 'a different class that includes Plumb::Attributes' do
    instance = Types::DifferentClass.new(name: 'Joe', thing: { name: 'foo' })
    expect(instance.name).to eq('Joe')
    expect(instance.thing.name).to eq('foo')
    expect(instance.thing).to be_a(Types::DifferentClass)
    expect(instance.thing).to be_a(Types::DifferentClass::Thing)
  end

  specify 'Data.===(instance)' do
    class_a = Types::Data[name: String]
    class_b = Types::Data[name: String]
    a = class_a.new(name: 'Joe')
    expect(class_a === a).to be true
    expect(class_b === a).to be false
  end

  specify 'private attributes' do
    klass = Class.new(Types::Data) do
      attribute :name, String
      private attribute :age, Integer

      def full = "#{name} (#{age})"
    end

    obj = klass.new(name: 'Joe', age: 20)
    expect { obj.age }.to raise_error(NoMethodError)
    expect(obj.full).to eq('Joe (20)')
  end

  specify 'writer: true' do
    klass = Class.new(Types::Data) do
      attribute :host, Plumb::Codec::HTTPURIEncoder, writer: true
      attribute :port, Types::Lax::Integer.default(80), writer: true
      attribute :thing do
        attribute :name, String, writer: true
      end
    end

    config = klass.new(thing: { name: 'foo' })
    expect(config.valid?).to be false
    expect(config.port).to eq 80

    config.host = 'http://example.com'
    expect(config.valid?).to be true
    expect(config.host).to be_a(URI::HTTP)
    expect(config.thing.name).to eq 'foo'
    expect(config.thing.name = 'bar').to eq 'bar'
    expect(config.thing.name).to eq 'bar'

    config.host = 10
    expect(config.valid?).to be false
    expect(config.errors[:host]).not_to be_empty
  end

  specify 'a nested-attributes block on a non-struct attribute raises' do
    expect do
      Class.new(Types::Data) do
        attribute(:foo, ->(r) { r }) { attribute :name, String }
      end
    end.to raise_error(ArgumentError, /not a struct class/)
  end
end
