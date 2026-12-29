# frozen_string_literal: true

module Plumb
  module Attributes
    # A module that provides a simple way to define a struct-like class with
    # attributes that are type-checked on initialization.
    #
    # @example
    #   class Person
    #     include Plumb::Attributes
    #
    #     attribute :name, Types::String
    #     attribute :age, Types::Integer[18..]
    #   end
    #
    #   person = Person.new(name: 'Jane', age: 20)
    #   person.valid? # => true
    #   person.errors # => {}
    #   person.name # => 'Jane'
    #
    # It supports nested attributes:
    #
    # @example
    #   class Person
    #     include Plumb::Attributes
    #
    #     attribute :friend do
    #       attribute :name, String
    #     end
    #   end
    #
    #   person = Person.new(friend: { name: 'John' })
    #
    # Or arrays of nested attributes:
    #
    # @example
    #   class Person
    #     include Plumb::Attributes
    #
    #     attribute :friends, Types::Array do
    #       atrribute :name, String
    #     end
    #   end
    #
    #   person = Person.new(friends: [{ name: 'John' }])
    #
    # Or use struct classes defined separately:
    #
    # @example
    #   class Company
    #     include Plumb::Attributes
    #     attribute :name, String
    #   end
    #
    #   class Person
    #     include Plumb::Attributes
    #
    #     # Single nested struct
    #     attribute :company, Company
    #
    #     # Array of nested structs
    #     attribute :companies, Types::Array[Company]
    #   end
    #
    # Arrays and other types support composition and helpers. Ex. `#default`.
    #
    #   attribute :companies, Types::Array[Company].default([].freeze)
    #
    # Passing a named struct class AND a block will subclass the struct and extend it with new attributes:
    #
    #   attribute :company, Company do
    #     attribute :address, String
    #   end
    #
    # The same works with arrays:
    #
    #   attribute :companies, Types::Array[Company] do
    #     attribute :address, String
    #   end
    #
    # Note that this does NOT work with union'd or piped structs.
    #
    #   attribute :company, Company | Person do
    #
    # ## Optional Attributes
    # Using `attribute?` allows for optional attributes. If the attribute is not present, its reader returns nil
    # and #to_h omits the key.
    #
    #   attribute? :company, Company
    #
    # ## Struct Inheritance
    # Structs can inherit from other structs. This is useful for defining a base struct with common attributes.
    #
    #   class BasePerson
    #     include Plumb::Attributes
    #
    #     attribute :name, String
    #   end
    #
    #   class Person < BasePerson
    #     attribute :age, Integer
    #   end
    #
    # ## [] Syntax
    #
    # The `[]` syntax can be used to define a struct in a single line.
    # Like Plumb::Types::Hash, suffixing a key with `?` makes it optional.
    #
    #   Person = Data[name: String, age?: Integer]
    #   person = Person.new(name: 'Jane')
    #
    def self.included(base)
      base.send(:extend, ClassMethods)
      base.define_singleton_method(:__plumb_struct_class__) { base }
    end

    # The struct class behind `node`, or nil. Structs appear in two shapes: a
    # Plumb::Attributes class itself (Types::Data subclasses are Composable
    # classes), or the Function that Composable.wrap builds around a plain
    # `include Plumb::Attributes` class — the class is the wrapped callable, so
    # it is reached via #fn (a Function's #children are its types). This is the
    # one owner of that representation fact — used by #build_nested and Codec's
    # rewriter.
    #
    # Keyed on Function#wraps_callable? rather than on the types the node declares:
    # boundary absorption can move a neighbouring type into a wrapper's slot (see
    # Function#absorb_input), and it wraps the same class either way.
    def self.struct_class(node)
      return node if node.is_a?(::Class) && node <= Attributes
      return nil unless node.is_a?(Plumb::Function) && node.wraps_callable?

      callable = node.fn
      callable.is_a?(::Class) && callable <= Attributes ? callable : nil
    end

    attr_reader :errors, :attributes

    def initialize(attrs = {})
      result = self.class._pipeline.resolve(attrs)
      if result.valid?
        assign_attributes(result.value)
        run_after_steps
      else
        halt_with(result)
      end
      freeze
    end

    def ==(other)
      other.is_a?(self.class) && other.attributes == attributes
    end

    # @return [Boolean]
    def valid? = !errors || errors.empty?

    # @param attrs [Hash]
    # @return [Plumb::Attributes]
    def with(attrs = BLANK_HASH)
      self.class.new(attributes.merge(attrs))
    end

    def inspect
      %(#<#{self.class}:#{object_id} [#{valid? ? 'valid' : 'invalid'}] #{attributes.map do |k, v|
        [k, v.inspect].join(':')
      end.join(' ')}>)
    end

    # Optional keys that were never given are omitted, so #to_h round-trips through .new.
    # @return [Hash]
    def to_h
      self.class._schema._schema.keys.each.with_object({}) do |key, memo|
        next if key.optional? && !attributes.key?(key.to_sym)

        key = key.to_sym
        value = attributes[key]
        val = case value
              when ::Array
                value.map { |v| v.respond_to?(:to_h) ? v.to_h : v }
              when ::NilClass
                nil
              else
                value.respond_to?(:to_h) ? value.to_h : value
              end
        memo[key] = val
      end
    end

    def to_hash = to_h

    def deconstruct(...) = to_h.values.deconstruct(...)
    def deconstruct_keys(...) = to_h.deconstruct_keys(...)

    private

    def assign_attributes(attrs = BLANK_HASH)
      raise ArgumentError, 'Must be a Hash of attributes' unless attrs.respond_to?(:to_h)

      @errors = {}
      result = self.class._schema.resolve(attrs.to_h)
      @attributes = prepare_attributes(result.value)
      @errors = result.errors unless result.valid?
    end

    def prepare_attributes(attrs) = attrs

    # A before step failed, so the schema never ran.
    # Attributes are frozen: writing one can't fix a failed step.
    def halt_with(result)
      @errors = step_errors(result)
      @attributes = (result.value.is_a?(::Hash) ? result.value.dup : {}).freeze
    end

    # Every step runs, so that all errors are collected. A failed step's returned value is
    # ignored, but in-place changes to the Hash it was given are not undone.
    def run_after_steps
      steps = self.class._after_steps
      return if steps.empty?

      if valid?
        steps.each do |step|
          # A fresh Result per step: built-in types flip theirs in place.
          result = step.call(Result.valid(@attributes))
          if result.invalid?
            @errors = merge_errors(@errors, step_errors(result))
          elsif result.value.is_a?(::Hash)
            # Merged, as Hash types drop undeclared keys, and the step may not own its Hash.
            @attributes = @attributes.merge(result.value) unless result.value.equal?(@attributes)
          else
            raise ArgumentError, "after steps must return a Hash of attributes, got #{result.value.inspect}"
          end
        end
      end
      # Writers don't run failed or skipped steps again, so they can't make this valid.
      @attributes = @attributes.dup.freeze unless valid?
    end

    # Never empty, as #valid? relies on it.
    def step_errors(result)
      errors = result.errors
      errors.is_a?(::Hash) && errors.any? ? errors : { base: errors }
    end

    def merge_errors(left, right)
      left.merge(right) do |_, a, b|
        next merge_errors(a, b) if a.is_a?(::Hash) && b.is_a?(::Hash)

        [a, b].flatten(1)
      end
    end

    # @see ._build_validated
    def _assign_validated(attrs)
      @errors = {}
      @attributes = prepare_attributes(attrs)
      run_after_steps
      freeze
    end

    module ClassMethods
      def _set_pipeline(pl)
        @_pipeline = pl
      end

      def _pipeline
        @_pipeline || Plumb::Types::Any
      end

      def _set_after_steps(steps)
        @_after_steps = steps
      end

      def _after_steps
        @_after_steps || BLANK_ARRAY
      end

      # Add a step to the processing pipeline that runs before attribute validation.
      # This allows you to transform or validate the input data before it's assigned to attributes.
      # An invalid step halts: attributes are not validated, and the instance (or result)
      # is invalid with the step's errors (under :base, unless they are a Hash).
      # Aliased as .step
      #
      # @param st [Plumb::Composable, #call, nil] A step object to add to the pipeline
      # @param block [Proc, nil] A block to use as a step (if st is nil)
      # @return [Class] Returns self for method chaining
      #
      # @example Transform input before validation
      #   class Person
      #     include Plumb::Attributes
      #
      #     before { |result| result.valid(result.value.transform_keys(&:to_sym)) }
      #     attribute :name, Types::String
      #   end
      #
      # @example Add custom validation
      #   class Person
      #     include Plumb::Attributes
      #
      #     before do |result|
      #       if result.value[:name].nil?
      #         result.invalid(errors: 'Name is required')
      #       else
      #         result
      #       end
      #     end
      #     attribute :name, Types::String
      #   end
      def before(st = nil, &block)
        @_pipeline = _pipeline >> (st || block)
        self
      end

      alias step before

      # Add a step that runs after attribute validation, with the Hash of coerced attributes.
      # Skipped unless all attributes are valid. All after steps run, even if one fails,
      # and their errors are merged. Non-Hash errors go under :base.
      # The returned Hash is merged into the attributes, and not validated against the schema again.
      #
      # @param st [Plumb::Composable, #call, nil] A step object
      # @param block [Proc, nil] A block to use as a step (if st is nil)
      # @return [Class] Returns self for method chaining
      #
      # @example
      #   class Period
      #     include Plumb::Attributes
      #
      #     attribute :from, Types::Date
      #     attribute :to, Types::Date
      #
      #     after do |r|
      #       r.value[:from] > r.value[:to] ? r.invalid(errors: { from: 'must be <= to' }) : r
      #     end
      #   end
      def after(st = nil, &block)
        @_after_steps = [*_after_steps, Composable.wrap(st || block)].freeze
        self
      end

      def _schema
        @_schema ||= HashClass.new
      end

      def inherited(subclass)
        subclass._set_pipeline _pipeline
        subclass._set_after_steps _after_steps
        _schema._schema.each do |key, type|
          subclass.attribute(key, type)
        end
        super
      end

      MUST_BE_HASH = ['Must be a Hash of attributes'].freeze

      # An instance from attributes already validated against this struct's schema —
      # a codec decoder's output — without validating again, which would re-run
      # converting fields on converted values. Skips #initialize; #prepare_attributes
      # and .after steps still run. Override it when building needs more. A struct with
      # .before steps is built by #new, as the steps expect.
      # @param attrs [Hash] validated, and owned by the new instance
      # @return [Plumb::Attributes]
      def _build_validated(attrs)
        return new(attrs) unless _pipeline.is_a?(AnyClass)

        allocate.tap { |instance| instance.send(:_assign_validated, attrs) }
      end

      # The Plumb::Callable interface
      # @param result [Plumb::Result]
      # @return [Plumb::Result]
      def call(result)
        return _result_for(result, result.value) if result.value.is_a?(self)
        return result.invalid(errors: MUST_BE_HASH) unless result.value.respond_to?(:to_h)

        # Some #to_h implementations reject malformed contents; treat that as invalid input.
        begin
          attributes = result.value.to_h
        rescue ::TypeError, ::ArgumentError
          return result.invalid(errors: MUST_BE_HASH)
        end

        _result_for(result, new(attributes))
      end

      # @param result [Plumb::Result]
      # @param instance [Plumb::Attributes]
      # @return [Plumb::Result] carrying the instance, its validity and errors
      def _result_for(result, instance)
        instance.valid? ? result.valid(instance) : result.invalid(instance, errors: instance.errors)
      end

      # Person = Data[:name => String, :age => Integer, title?: String]
      def [](type_specs)
        type_specs = type_specs._schema if type_specs.is_a?(Plumb::HashClass)
        klass = Class.new(self)
        type_specs.each do |key, type|
          klass.attribute(key, type)
        end
        klass
      end

      # node name for visitors
      def node_name = :data

      # A Data type joins Composable via `extend`, so it doesn't pick up the
      # Equality hooks the subtype engine calls. Structural subtyping delegates
      # to the underlying schema (a HashClass): a Data type is a subtype of
      # `other` exactly when its schema is. `other` may be another Data type
      # (compared schema-to-schema), a HashClass, or any Plumb type. Recurse via
      # Plumb::Subtyping.subtype?, never #<= (which on a Class is Ruby's own
      # class-hierarchy operator).
      def subtype_of?(other)
        other = other._schema if other.respond_to?(:node_name) && other.node_name == :data
        Plumb::Subtyping.subtype?(_schema, other)
      end

      # Mirror hook (see Composable#supertype_of?). A Data type claims a subtype
      # only where its schema does — which by default is nothing.
      def supertype_of?(other) = _schema.supertype_of?(other)

      # attribute(:friend) { attribute(:name, String) }
      # attribute(:friend, MyStruct) { attribute(:name, String) }
      # attribute(:name, String)
      # attribute(:friends, Types::Array) { attribute(:name, String) }
      # attribute(:friends, Types::Array) # same as Types::Array[Types::Any]
      # attribute(:friends, []) # same as Types::Array[Types::Any]
      # attribute(:friends, Types::Array[Person])
      # attribute(:friends, [Person])
      #
      def attribute(name, type = Types::Any, writer: false, &block)
        # Key accepts String or Symbol, with optional '?' suffix for optional keys
        # for Data structs, we always convert to Symbol keys
        key = Key.wrap(name, symbolize: true)
        name = key.to_sym
        type = Composable.wrap(type)

        if block_given? # :foo, Array[Data] or :foo, Struct
          type = __plumb_struct_class__ if type == Types::Any
          type = Plumb.decorate(type) do |node|
            if node.is_a?(Plumb::ArrayClass)
              child = node.children.first
              child = __plumb_struct_class__ if child == Types::Any
              Types::Array[build_nested(name, child, &block)]
            # A wrapper function holds a caller-supplied callable — possibly a struct
            # class, possibly not; #build_nested raises if it isn't. Deliberately NOT
            # every Function: a #transform / #build / coercion wraps a lambda Plumb
            # built, which a nested-attributes block has no business rewriting.
            elsif (node.is_a?(Plumb::Function) && node.wraps_callable?) ||
                  (node.is_a?(Class) && node <= Plumb::Attributes)
              build_nested(name, node, &block)
            else
              node
            end
          end
        end

        @_schema = _schema + { key => type }
        __plumb_define_attribute_reader_method__(name)
        return name unless writer

        __plumb_define_attribute_writer_method__(name)
      end

      def __plumb_define_attribute_reader_method__(name)
        define_method(name) { @attributes[name] }
      end

      def __plumb_define_attribute_writer_method__(name)
        define_method("#{name}=") do |value|
          type = self.class._schema.at_key(name)
          result = type.resolve(value)
          @attributes[name] = result.value
          if result.valid?
            @errors.delete(name)
          else
            @errors.merge!(name => result.errors)
          end
          result.value
        end
      end

      def attribute?(name, *args, &block)
        attribute(Key.new(name, optional: true), *args, &block)
      end

      def build_nested(name, node, &block)
        klass = Plumb::Attributes.struct_class(node)
        unless klass
          raise ArgumentError,
                "attribute #{name.inspect} was given a nested-attributes block, " \
                "but its type #{node.inspect} is not a struct class"
        end

        sub = Class.new(klass)
        sub.instance_exec(&block)
        __set_nested_class__(name, sub)
        Composable.wrap(sub)
      end

      def __set_nested_class__(name, klass)
        name = name.to_s.split('_').map(&:capitalize).join.sub(/s$/, '')
        const_set(name, klass) unless const_defined?(name)
      end
    end
  end
end
