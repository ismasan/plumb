# frozen_string_literal: true

module Plumb
  # The nodes behind Codec.partial_encoder, which encodes struct instances that are
  # still invalid, eg. half-filled ones.
  #
  # A nested invalid struct encodes to a VALID result, so that whatever contains it
  # (an Array, a union, a map) treats it as any other value. The outermost node,
  # Root, reports the errors.
  module PartialEncoding
    def self.partial?(value) = value.is_a?(Plumb::Attributes) && !value.valid?

    # @param type [Composable] a struct type
    # @param codec [Class<Plumb::Codec>]
    # @return [Root]
    def self.build(type, codec)
      type = Composable.wrap(type)
      unless Plumb::Attributes.struct_class(type)
        raise ArgumentError, "expected a struct class (Types::Data or Plumb::Attributes), got #{type.inspect}"
      end

      Root.new(type, Rewriter.new(codec, :encode).call(type))
    end

    # Encodes valid instances as `type >> codec` does. For an invalid one, the result
    # carries what could be encoded, and the instance's errors.
    class Root < Function
      def call(result)
        struct = result.value
        return super unless PartialEncoding.partial?(struct)

        encoded = @output_type.call(result)
        encoded.valid? ? encoded.invalid(errors: struct.errors) : encoded
      end
    end

    # An encoding step that also takes invalid instances of the struct it encodes.
    class Step < Function
      # @param struct_class [Class<Plumb::Attributes>]
      # @param step [Function] the step for valid values
      def initialize(struct_class, step)
        @struct_class = struct_class
        @step = step
        super(step.input_type, step.output_type, step.fn, identity: [:partial, step.identity])
      end

      def with_children(children) = self.class.new(@struct_class, @step.with_children(children))

      def call(result)
        struct = result.value
        return super unless PartialEncoding.partial?(struct)

        unless struct.is_a?(@struct_class)
          checked = @input_type.call(result)
          return checked.map(@fn).map(@output_type) if checked.valid?

          # Left untouched for the other branches of a union.
          return result.invalid(struct, errors: checked.errors)
        end

        encoded = @fn.call(Result.valid(struct))
        # A custom encoder that failed. There's nothing encoded to keep.
        return encoded unless encoded.valid?

        Result.valid(encoded.map(@output_type).value)
      end
    end

    # The containers below usually give back their input when they fail, with any
    # structs in it unencoded. These keep the encoded values, as Array and Hash do.

    class Union < Or
      def call(result)
        original = result.value
        left = @left.call(result)
        return left if left.valid?

        left_value = left.value
        left_errors = left.errors
        right = @right.call(result.reset(original))
        return right if right.valid?

        # The branch that encoded the most, if any did.
        encoded = [left_value, right.value].reject { |value| value.equal?(original) }
        value = encoded.max_by { |v| v.is_a?(::Hash) || v.is_a?(::Array) ? v.size : 0 }
        right.invalid(encoded.empty? ? original : value, errors: Disjunction.merge_errors(left_errors, right.errors))
      end
    end

    class Tuple < TupleClass
      def call(result)
        original = result.value
        result = super
        return result if result.valid? || !original.is_a?(::Array) || original.size != children.size

        values = children.zip(original).map { |type, value| type.resolve(value).value }
        result.invalid(values, errors: result.errors)
      end
    end

    class Map < HashMap
      def call(result)
        original = result.value
        result = super
        return result if result.valid? || !original.is_a?(::Hash)

        key_type, value_type = children
        values = original.to_h { |k, v| [key_type.resolve(k).value, value_type.resolve(v).value] }
        result.invalid(values, errors: result.errors)
      end
    end

    class Rewriter < Codec::Rewriter
      private

      def visit_struct(original, struct, path)
        Step.new(struct, super)
      end

      def replace(type, enc, path)
        struct = Plumb::Attributes.struct_class(type.is_a?(AttributeValueMatch) ? type.type : type)
        struct ? Step.new(struct, super) : super
      end

      def visit_or(type, path)
        node = super
        node.is_a?(Disjunction) && !node.equal?(type) ? Union.new(*node.children) : node
      end

      def visit_tuple(type, path)
        node = super
        node.equal?(type) ? node : Tuple.new(*node.children)
      end

      # A filtered map drops what it can't encode, so it has nothing to keep.
      def visit_hash_map(type, path)
        node = super
        node.equal?(type) || !node.instance_of?(HashMap) ? node : Map.new(*node.children)
      end
    end
  end
end
