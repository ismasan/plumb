# frozen_string_literal: true

require 'plumb/composable'
require 'plumb/encoder'

module Plumb
  # A group of {Encoder}s that applies itself to whole types at composition
  # time. A Codec knows nothing about any particular format — only its
  # encoders, plus a list of pass-through types (`.noop`) already valid in
  # the target format.
  #
  #   class JSONCodec < Plumb::Codec
  #     noop Types::String, Types::Integer, Types::Float, Types::Numeric,
  #          Types::True, Types::False, Types::Nil, Types::Hash, Types::Array
  #
  #     encoder JSONDateRangeEncoder    # Hash[from: Date, to: Date] <=> DateRange
  #     encoder ISODateEncoder          # String <=> Date
  #   end
  #
  #   JSONPerson    = JSONCodec >> Person  # decode: input structures -> Person
  #   EncodedPerson = Person >> JSONCodec  # encode: Person -> output structures
  #
  # Composing rewrites the type deeply: every field (at any depth) whose type
  # matches an encoder's output type is replaced with the oriented
  # encoder step (a plain Function, see Encoder.step); noop-matched types
  # pass through unchanged; anything else
  # raises Plumb::TypeError at composition time, naming the field path. An
  # encoder's input type is itself rewritten through the same codec, so
  # nested non-native values resolve via other encoders in the group.
  #
  # The Codec leaves no runtime node behind — the result is ordinary Plumb
  # algebra, so parsing, subtyping and visitors work on it unchanged. It works
  # on any type, not just Hash schemas: `JSONCodec >> Types::Date` returns the
  # matched encoder's decode step.
  #
  class Codec
    class << self
      # Register one or more Encoder subclasses, in matching-priority order.
      # The registry is inheritable: subclassing a codec extends it, and a
      # subclass's encoders take precedence over inherited ones when their
      # types are equivalent.
      def encoder(*encoder_classes)
        encoder_classes.each do |enc|
          unless enc.is_a?(::Class) && enc < Encoder
            raise ArgumentError, "expected an Encoder subclass, got #{enc.inspect}"
          end

          encoders << enc
        end
        self
      end

      # Register pass-through types: values of these types are already valid
      # in the codec's target format and are left untouched — they rewrite to
      # nothing. Real encoders always match first, so a noop never shadows a
      # registered encoder for the same type.
      def noop(*types)
        types.each { |t| noop_types << Composable.wrap(t) }
        self
      end

      # A subclass starts from a COPY of its parent's registries and appends its own,
      # so `encoders` reads inherited-first, own-last (later registrations win ties in
      # matching). Copied at subclass time rather than resolved at read time because
      # registration happens in a class body: a parent is complete before a subclass
      # of it exists.
      def inherited(subclass)
        super
        subclass.encoders = encoders.dup
        subclass.noop_types = noop_types.dup
      end

      def encoders = @encoders ||= []
      def noop_types = @noop_types ||= []

      # Only #inherited seeds a registry; everything else registers through
      # #encoder / #noop.
      attr_writer :encoders, :noop_types
      protected :encoders=, :noop_types=

      # Decode direction: rewrite `other` so it accepts the encoders' input form
      # and produces the output values `other` describes. The rewritten type
      # REPLACES the composition — no codec node remains.
      def >>(other)
        Rewriter.new(self, :decode).call(Composable.wrap(other))
      end

      # Both directions for a type, as a [decoding, encoding] pair:
      #
      #   decoder, encoder = Plumb::Codec::JSON.for(Person)
      #   decoder.parse(input_data) # => a Person hash
      #   encoder.parse(person)     # => output structures
      #
      # @param type [Composable, Object]
      # @return [Array(Composable, Composable)]
      def for(type)
        type = Composable.wrap(type)
        [self >> type, type >> self]
      end

      # An encoder that also takes invalid instances of a struct, eg. to render a form
      # for a half-filled one. Valid instances encode as they do with `type >> codec`.
      #
      #   encoder = Plumb::Codec::Forms.partial_encoder(Person)
      #   result = encoder.resolve(Person.new(name: 'Joe'))
      #   result.value  # => { 'name' => 'Joe' }
      #   result.valid? # => false
      #   result.errors # => { age: 'Must be a Integer' }
      #
      # Attributes that aren't set are left out, and values that can't be encoded are kept
      # as they are. This applies to nested structs too. An invalid instance always gives
      # an invalid result, so #parse still raises.
      #
      # A custom Encoder for a struct is called with the invalid instance, so its #encode
      # can get nil attributes. If it raises, that struct is kept as it is.
      #
      # @param type [Class<Plumb::Attributes>] a struct class
      # @return [Composable]
      # @raise [ArgumentError] if the type is not a struct class
      def partial_encoder(type) = PartialEncoding.build(type, self)

      # Encode direction, reached when the codec is the RIGHT operand
      # (`Person >> JSONCodec` — see Composable.resolve_operand): build an encode
      # rewrite of what `left` produces. Composable#>> then composes
      # `And(left, rewrite)`: the left validates its input once, the
      # rewrite encodes. Building from `left`'s OUTPUT (not `left` itself)
      # avoids re-running its coercions on already-parsed values.
      def to_plumb_type(op:, left:)
        unless op == :>>
          raise Plumb::TypeError, "#{inspect} only composes with #>> (got #{op}); a Codec is not a value type"
        end

        left = Composable.wrap(left)
        # A plain-include struct wraps as an opaque Step (output Any), so its
        # rewrite target is the struct node itself, not its resolved output.
        target = Plumb::Attributes.struct_class(left) ? left : Plumb::Subtyping.resolved_output(left)
        Rewriter.new(self, :encode).call(target)
      end

      def |(_other) = raise Plumb::TypeError, "#{inspect} only composes with #>>; a Codec is not a value type"
      alias & |

      # A Codec is not a value type, and has no node to stand in for one. Both of
      # these say so at the point of the mistake — without #to_composable,
      # Composable.wrap would see a `#call` and build an opaque step out of the class.
      def to_composable = raise(Plumb::TypeError, "#{inspect} is not a type; compose it with a type via #>>")

      def call(_result)
        raise Plumb::TypeError, "#{inspect} is not a runtime type; compose it with a type via #>>"
      end

      # The best matching encoder for `type`, or nil. Matching is against each
      # encoder's output type — schemas are written in output
      # terms in both directions. Most-specific wins; equivalent types
      # tie-break to the last registered; incomparable multi-matches raise.
      def encoder_for(type, path = BLANK_ARRAY)
        matches = encoders.select { |e| Plumb::Subtyping.subtype?(type, e.output_type) }
        return nil if matches.empty?
        return matches.first if matches.size == 1

        minimal = matches.reject do |e|
          # e is dominated when another match's output type is strictly narrower.
          matches.any? do |o|
            !o.equal?(e) && Plumb::Subtyping.strict_subtype?(o.output_type, e.output_type)
          end
        end

        first = minimal.first
        unless minimal.all? { |e| Plumb::Subtyping.equivalent?(e.output_type, first.output_type) }
          raise Plumb::TypeError,
                "#{inspect}: #{at_path(path)} (#{type.inspect}) matches multiple incomparable encoders: " \
                "#{minimal.map(&:inspect).join(', ')}. Register a more specific encoder or restructure."
        end

        minimal.last
      end

      # Is `type` (one side of it, per direction) covered by the registered noop
      # types? Decode checks what the type ACCEPTS (it will be fed raw input
      # data); encode checks what it PRODUCES (its output lands in the encoded
      # document).
      def noop?(type, direction)
        return false unless noop_union

        side = direction == :decode ? Plumb::Subtyping.accepted_type(type) : Plumb::Subtyping.resolved_output(type)
        # A pure filter with an opaque side is judged by the type itself: a
        # bare-matcher Constraint (a branch of a factored refinement union, eg.
        # the `String[/\Atrue\z/i] | String['1']` boolean input type) reports Any
        # as its accepted type, but as a value-preserving refinement it IS its
        # own honest description.
        side = type if side.is_a?(AnyClass) && Plumb::Subtyping.value_preserving?(type)
        Plumb::Subtyping.subtype?(side, noop_union)
      end

      # Is this concrete VALUE covered by the noop types? Used for Static nodes,
      # whose fixed value can be validated directly — subtyping over the node
      # can't relate an atomic Static to a container noop (`Static[[]]` vs
      # `Types::Array`), but the value itself can just be checked.
      def noop_value?(value)
        return false unless noop_union

        noop_union === value
      end

      def at_path(path) = path.empty? ? 'the root type' : "field `#{path.join('.')}`"

      # Named, so an anonymous `Class.new(Codec)` still says what it carries.
      def inspect = "#{name || superclass.name}[#{encoders.map(&:inspect).join(', ')}]"

      private

      # Derived from #noop_types, so resolved once — after boot, when the first
      # composition asks.
      def noop_union
        return @noop_union if defined?(@noop_union)

        @noop_union = noop_types.reduce(:|)
      end
    end

    Entry = Data.define(:decoder, :encoder)
    NoEntryError = Class.new(KeyError)

    # An INSTANCE is a registry of composed [decoder, encoder] pairs, so the
    # per-message path is just #parse. Keys are the app's own — a tag for
    # self-describing payloads, or the type itself:
    #
    #   registry = Plumb::Codec::JSON.new do |c|
    #     c.register('person.created', Person)  # tag -> type
    #     c.register(Types::Date)               # key defaults to the type
    #   end
    #   registry.decode('person.created', payload)
    #   registry.encode(Types::Date, Date.today)
    #
    # Built with a block it is FROZEN — a closed set, declared at boot. Built
    # without one it stays open and composes type keys on first use, so an app
    # need not enumerate them; #freeze seals it later.
    def initialize(&)
      @entries = {}
      @lock = Mutex.new
      return unless block_given?

      yield self
      freeze
    end

    def freeze
      @entries.freeze
      super
    end

    # Named, not splatted: both sides are types that #parse, so a swapped pair would
    # decode where it should encode without anything raising.
    def register(key, type = key)
      raise FrozenError, "#{inspect} is sealed; register before freezing it" if frozen?

      entry = build_entry(type)
      @lock.synchronize { @entries[key] = entry }
      self
    end

    def key?(key) = !read(key).nil?

    def decode(key, payload) = entry(key).decoder.parse(payload)
    def encode(key, payload) = entry(key).encoder.parse(payload)

    def inspect
      %(#<#{self.class}:#{object_id} [#{@entries.size} entries]>)
    end

    # The deep rewrite walker. Top-down, per node:
    #
    #   1. Static values, Or/And chains and transparent wrappers recurse into
    #      their parts first — they can carry generator machinery (a
    #      `.default`'s `Undefined >> Static` guard) that a wholesale
    #      replacement would drop (see #visit);
    #   2. a real encoder match replaces the node whole (its input type is
    #      recursively rewritten through the same codec, cycle-guarded);
    #   3. structured composites (Hash schemas, typed Arrays/Tuples/HashMaps)
    #      recurse into their children — AFTER encoder matching, so an encoder
    #      can target a specific composite shape, but BEFORE the noop check,
    #      so a generic `noop Types::Hash` can't swallow a structured schema;
    #   4. decoding, a converting leaf (a Function, a Plumb::Implementation, a
    #      struct) has what it ACCEPTS rewritten through the codec and put in
    #      front of it, so the step is fed the decoded value (see #bridge_input);
    #   5. remaining leaves pass through when noop-covered, otherwise raise with
    #      the dotted field path.
    #
    # Untouched subtrees keep their identity (the original node is returned),
    # so noop pass-through adds no nodes.
    class Rewriter
      def initialize(codec, direction)
        @codec = codec
        @direction = direction # :decode | :encode
        @deferred_memo = {}.compare_by_identity
        @input_memo = {}.compare_by_identity
        @match_memo = {}.compare_by_identity
        @noop_memo = {}.compare_by_identity
        @bridge_memo = {}.compare_by_identity
        @key_memo = {}
        @input_stack = []
        @root = nil
      end

      def call(type)
        @root = type
        visit(type, BLANK_ARRAY)
      end

      private

      # Encoder matching and the noop check are pure functions of the (frozen)
      # type node, the codec and the direction — but each costs a subtype? walk
      # per registered encoder, and the same type object recurs across the
      # fields of a schema (a shared `Types::Date` constant, a repeated
      # `Types::String`). Memoize both per rewrite. As with @input_memo, `path`
      # only feeds error text, so the first visit's path is the one reported.
      def encoder_for(type, path)
        @match_memo.fetch(type) { @match_memo[type] = @codec.encoder_for(type, path) }
      end

      def noop?(type)
        @noop_memo.fetch(type) { @noop_memo[type] = @codec.noop?(type, @direction) }
      end

      def visit(type, path)
        # These nodes are handled BEFORE encoder matching, because a wholesale
        # replacement would drop machinery that is subtype-wise invisible:
        #
        # - a Static's fixed value matches an encoder atomically
        #   (`Static[a_date]` is a subtype of Date), and replacing it with a
        #   step expecting encoded input loses the static behaviour (eg. the
        #   default value in a `.default(...)`);
        # - Or/And chains and transparent wrappers can carry generator guards
        #   (`(Undefined >> Static) | T`, the #default shape) — the whole
        #   composition IS a subtype of T, so an encoder would match and
        #   swallow the guard. Recursing rewrites the data-bearing parts and
        #   keeps the machinery; an encoder with a union output type still
        #   matches at branch level.
        #
        # Untouched subtrees come back identical, so there is no shortcut to
        # take here — a whole-composite noop check would let a container-top
        # noop (`noop Types::Array`) swallow a rewritable union
        # (`Array[Date] | String`).
        case type
        when Deferred then return visit_deferred(type, path)
        when StaticClass then return visit_static(type, path)
        when Disjunction then return visit_or(type, path)
        # Intersection BEFORE Conjunction — it is one too, and the two need
        # opposite treatment (a meet may be reordered, a pipeline may not).
        when Intersection then return visit_intersection(type, path)
        when Conjunction then return visit_composition(type, path)
        # Transparent wrappers: NodeMapper owns how each is rebuilt, so there is no
        # second table of recipes to keep in step with it.
        when Metadata, Policy, Composable::Node
          return NodeMapper.map(type) { |t| visit(t, path) }
        end

        # Before encoder matching, for the Static reason: a source IS a subtype of what
        # it declares, so an encoder would replace the code that produces the value.
        return visit_source(type, path) if source_step?(type)

        enc = encoder_for(type, path)
        return replace(type, enc, path) if enc

        # #resolved_output collapses `Person.where(...)` to the bare AVM. Encode it as
        # its base: as a leaf it passes the noop check (struct <: Hash) unencoded.
        return visit(type.type, path) if @direction == :encode && type.is_a?(AttributeValueMatch)

        case type
        when HashClass then visit_hash(type, path)
        when FilteredHash then visit_filtered_hash(type, path)
        when ArrayClass, StreamClass then visit_array(type, path)
        when TupleClass then visit_tuple(type, path)
        when HashMap then visit_hash_map(type, path)
        when TaggedHash then visit_tagged_hash(type, path)
        else
          if (struct = Plumb::Attributes.struct_class(type))
            visit_struct(type, struct, path)
          else
            visit_leaf(type, path)
          end
        end
      end

      # A leaf: nothing to recurse into structurally. It survives when it is OPAQUE,
      # when the format already carries it (the noop check), or — decoding — when the
      # codec can bridge what it CONSUMES.
      def visit_leaf(type, path)
        return type if opaque_step?(type)

        bridge_input(type, path) || noop_or_fail(type, path)
      end

      # An OPAQUE step (`Any -> Any`) is a black box — a `#generate` generator, a bare
      # proc in a schema. It names no type to rewrite, so it passes through, and what
      # it emits lands unencoded, exactly as its `Any` output says.
      def opaque_step?(type) = type.is_a?(Plumb::TypedStep) && type.opaque?

      # A SOURCE step declares `Any -> T`: it produces a T out of whatever it is
      # handed. The `#default { }` generator is one.
      def source_step?(type)
        type.is_a?(Plumb::TypedStep) && type.input_type.is_a?(AnyClass) && !type.output_type.is_a?(AnyClass)
      end

      # DECODE: leave it alone. Accepting `Any` it already accepts the encoded form,
      # and it produces the decoded value itself (`Date.default { Date.today }` yields
      # a Date, not a wire string).
      #
      # ENCODE: the rewrite is composed AFTER the type it encodes (see
      # Codec#to_plumb_type), so the source has already run and the T it declared is
      # what sits here. Rewriting the node would run the generator a second time.
      def visit_source(type, path)
        @direction == :decode ? type : visit(type.output_type, path)
      end

      # DECODE: a converting leaf (a Function, a Plumb::Implementation — any node
      # whose accepted type is a distinct node) consumes values the encoded
      # document does not carry: `Hash[time: Time] -> Thing` wants a Time, a JSON
      # document has a String. Rewrite what it ACCEPTS through this codec and put
      # that in front, so the step is fed the decoded value and is itself
      # preserved. This is exactly the rule #visit_struct applies to a struct's
      # schema — a struct IS such a node (`Hash[...] -> Person`) — generalized to
      # every converting node. (Structs keep their own branch: encoding, they
      # also need the `#attributes` extraction.)
      #
      # Returns nil when it does not apply: a leaf that accepts itself (any plain
      # matcher), an opaque one, or one whose accepted side is already native —
      # there the rewrite comes back identical and the noop check decides.
      #
      # ORDERING: this must run BEFORE the noop check, not after. A step
      # accepting a typed Hash is "covered" by a generic `noop Types::Hash` — the
      # same container-top shadowing #visit's ordering avoids for a HashClass
      # node — so deferring to the noop check passes it through unrewritten and
      # yields a decoder that type-errors at runtime.
      def bridge_input(type, path)
        return nil unless @direction == :decode

        accepted = Plumb::Subtyping.accepted_type(type)
        return nil if accepted.equal?(type) || accepted.is_a?(AnyClass)

        rewritten = @bridge_memo.fetch(type) do
          @bridge_memo[type] = visit(accepted, path + ["<#{type.inspect} input>"])
        end
        return nil if rewritten.equal?(accepted)

        # The same node shape #visit_struct builds: ONE Function, whose input is
        # the decoded form and whose output type IS the step (a Function's output
        # stage calls it). So the JSON Schema describes the encoded side only —
        # an `And` would merge the step's own input type back in and leak the
        # decoded type into the wire description.
        Function.new(rewritten, type, Plumb::NOOP)
      end

      # A struct (Types::Data / Plumb::Attributes) is a Hash schema plus a
      # constructor. Decoding, the rewritten schema turns input fields into
      # output values and the step builds the instance from them without
      # validating again (the output stage then passes the instance through).
      # Encoding, the class validates/constructs the
      # instance, `#attributes` exposes the output values (shallow — nested
      # structs stay instances and are handled by their own rewritten nodes,
      # unlike the deep #to_h), and the encode-rewritten schema turns them
      # into input values. Either way a single Function node, so accepted/
      # produced types and the JSON Schema stay honest.
      def visit_struct(original, struct, path)
        schema = visit(struct._schema, path)
        if @direction == :decode
          # All fields input-native already: the struct validates and
          # constructs by itself.
          return original if schema.equal?(struct._schema)

          # The rewritten schema has validated and converted every field, so the
          # instance is built without running the struct's own schema again.
          build = lambda do |result|
            struct._result_for(result, struct._build_validated(result.value))
          end
          Function.new(schema, struct, build, identity: [:struct_decode, struct])
        else
          # The lambda is fresh per call, so name what the step IS as its identity —
          # otherwise `(Person >> Codec) == (Person >> Codec)` is false while the
          # decode direction (which passes NOOP) is true. @see Function#==
          Function.new(struct, schema, ->(result) { result.valid!(result.value.attributes) },
                       identity: [:struct_encode, struct])
        end
      end

      # A Static ignores its input and emits a fixed value (eg. the default in
      # a `.default(...)` composition). Decoding, that value is part of the
      # output structure the schema declares — keep it as-is.
      #
      # Encoding is different: the suffix runs on values the schema has
      # ALREADY produced (the Static ran when the schema did), and
      # resolved_output collapses the `Undefined >> Static` guard of a
      # #default, leaving the Static as an always-matching first Or branch —
      # re-running it would clobber the actual value with the default. So on
      # encode a Static becomes a CHECKED value: match the static value
      # (against the VALUE, not the node — subtyping can't relate an atomic
      # Static to a container noop), then emit its input form — the value
      # itself when noop-covered, or its encoding, computed once here at
      # composition time (the value is fixed, so its encoding is too).
      def visit_static(type, path)
        return type if @direction == :decode

        value = type.children.first
        # Encoder match FIRST, then noop — mirrors the invariant that real
        # encoders always take precedence over pass-through types. Otherwise a
        # static default whose value happens to satisfy a broad noop (eg. a
        # BigDecimal under the Numeric noop) would emit raw instead of encoding.
        if (enc = encoder_for(type, path))
          encoded = replace(type, enc, path).parse(value)
          Conjunction.build(ValueClass.new(value), StaticClass.new(encoded.freeze))
        elsif @codec.noop_value?(value)
          ValueClass.new(value)
        else
          noop_or_fail(type, path)
        end
      end

      # Replace a matched type with the oriented Step. The encoder's input
      # type is itself rewritten through this codec — that's what lets
      # `Hash[from: Date, to: Date]` resolve its Dates via a String<=>Date
      # encoder in the same group. The rewritten input type (and, when the
      # matched type is a value-preserving strict subtype of the encoder's
      # output, the narrowed type) are spliced into the Step, so each rewritten
      # field stays a single node.
      def replace(type, enc, path)
        # An encoder whose own input type contains its output type re-matches
        # while we rewrite that input (enc is on the stack). If that output is
        # noop-covered it's a literal acceptance, not a recursive encoding —
        # leave the type alone (eg. Forms' NilEncoder input `String[''] | Nil`,
        # so a nullable field decodes a literal nil). Otherwise it's a genuine
        # input-type cycle.
        if @input_stack.include?(enc)
          return type if noop?(type)

          raise Plumb::TypeError,
                "#{@codec.inspect}: encoder input-type cycle: #{(@input_stack + [enc]).map(&:inspect).join(' -> ')}"
        end

        # A generic encoder builds its input from the matched type (see
        # Encoder.input_type_for), so the input — and its rewrite — vary per
        # matched type, NOT per encoder: memoize by matched type (direction is
        # fixed per Rewriter; the path only feeds error text on the first
        # visit). Fields sharing a type object (eg. the same `Types::Date`
        # constant) still rewrite their input once.
        input = enc.input_type_for(type)
        rewritten_input = @input_memo.fetch(type) do
          @input_stack.push(enc)
          @input_memo[type] = visit(input, path + ["<#{enc.inspect} input>"])
        ensure
          @input_stack.pop
        end

        # Splice the input into the step unless it is the encoder's declared
        # input type unchanged (then the base step already carries it). A
        # generic encoder's member-specialized input is never that base type, so
        # it is always spliced — the step reports the specific input, not the top.
        input_arg = rewritten_input.equal?(enc.input_type) ? nil : rewritten_input
        enc.step(@direction, input_side: input_arg, output_side: narrowed_side(type, enc))
      end

      # When the matched type is strictly narrower than the encoder's declared
      # output AND is a pure filter, keep it as the output-side check (decode
      # re-validates the produced value against it; encode validates the input
      # against it). A value-CONVERTING narrower type is dropped — re-running
      # its conversion on an already-decoded value would be wrong; the
      # encoder's declared type stands in.
      def narrowed_side(type, enc)
        return nil unless Plumb::Subtyping.value_preserving?(type)
        return nil unless Plumb::Subtyping.strict_subtype?(type, enc.output_type)

        type
      end

      def visit_hash(type, path)
        return noop_or_fail(type, path) if type._schema.empty? # the bare "any Hash" — a leaf

        changed = false
        schema = type._schema.each_with_object({}) do |(key, field), acc|
          field_path = path + [key.literal? ? key.to_s : key.inspect]
          mapped = visit(field, field_path)
          wkey = key.literal? ? wire_key(key) : matcher_wire_key(key, field_path)
          changed ||= !mapped.equal?(field) || !wkey.equal?(key)
          acc[wkey] = mapped
        end
        changed ? type.class.new(schema:) : type
      end

      # A Symbol key is a value like any other, so its wire name is what the codec
      # encodes a Symbol to — fixed, so computed here. The key is ALIASED: decoding
      # reads the wire name and emits the Symbol, encoding the reverse (see
      # Key#aliased?). A codec with no Symbol encoder leaves keys alone.
      def wire_key(key)
        name = key.to_key
        wire = wire_name(name) if key.literal? && name.is_a?(::Symbol)
        return key if wire.nil? || wire == name

        to, from = @direction == :decode ? [name, wire] : [wire, name]
        Key.new(to, optional: key.optional?, from:)
      end

      # A matcher key (`Types::Symbol => V`) rewrites like a HashMap key type.
      def matcher_wire_key(key, path)
        matcher = visit_map_key(key.matcher, path)
        matcher.equal?(key.matcher) ? key : Key.new(matcher)
      end

      def wire_name(sym)
        @key_memo.fetch(sym) { @key_memo[sym] = encoder_for(Types::Symbol, BLANK_ARRAY)&.encode(sym) }
      end

      # DECODE rewrites the schema a filter FILTERS and rebuilds the filter around it,
      # so decoding happens inside it, per field: #bridge_input's spliced step would
      # decode the whole hash first, making one unreadable field fatal — what
      # .filtered exists to avoid. (The filtered Array and HashMap need none of this;
      # being containers they rewrite through #visit_array / #visit_hash_map.)
      #
      # ENCODE: `resolved_output` reduces the filter to its relaxed schema before the
      # rewrite, so this is only reached defensively.
      def visit_filtered_hash(type, path)
        return visit(type.output_type, path) unless @direction == :decode

        schema = visit(type.input_type, path)
        schema.equal?(type.input_type) ? type : schema.filtered
      end

      def visit_array(type, path)
        return noop_or_fail(type, path) if type.children.first.is_a?(AnyClass) # untyped — a leaf

        NodeMapper.map_children(type) { |element| visit(element, path + ['[]']) }
      end

      def visit_tuple(type, path)
        members = type.children.each_with_index.map { |m, i| visit(m, path + ["[#{i}]"]) }
        members.zip(type.children).all? { |v, m| v.equal?(m) } ? type : type.of(*members)
      end

      def visit_hash_map(type, path)
        key_type, value_type = type.children
        k = visit_map_key(key_type, path)
        v = visit(value_type, path + ['{}'])
        # type.class (not HashMap) to preserve FilteredHashMap's leniency.
        k.equal?(key_type) && v.equal?(value_type) ? type : type.class.new(k, v)
      end

      # Keys rewrite like values, with two differences. A key type the codec
      # can't rewrite stays as it is: maps were keyed by raw input before codecs
      # rewrote keys at all. And decoding still accepts the decoded form, as
      # an aliased literal key does (see #wire_key).
      def visit_map_key(key_type, path)
        k = visit(key_type, path + ['<key>'])
        return k if k.equal?(key_type) || @direction == :encode

        Disjunction.build(k, key_type)
      rescue Plumb::TypeError
        key_type
      end

      # A tagged union of Hash variants discriminated by a key: rewrite each
      # variant schema (all HashClasses); the tag key's literal value is a
      # native pass-through, so the discriminator survives.
      def visit_tagged_hash(type, path)
        base = type.hash_type
        # The bare Hash base is a leaf this codec may not cover; it rewrites to itself anyway.
        base = visit(base, path) unless base._schema.empty?
        variants = type.children.map { |variant| visit(variant, path) }
        key = wire_key(type.key)
        unchanged = base.equal?(type.hash_type) && key.equal?(type.key) &&
                    variants.each_with_index.all? { |v, i| v.equal?(type.children[i]) }
        unchanged ? type : type.class.new(base, key, variants)
      end

      # Rewriting can collapse two branches onto the SAME node — encoding a
      # `#default { }`, both resolve to the type. Keep one: the second is unreachable,
      # and a failing encode would otherwise report its errors twice.
      def visit_or(type, path)
        left, right = type.children
        l = visit(left, path)
        r = visit(right, path)
        return type if l.equal?(left) && r.equal?(right)

        l == r ? l : Disjunction.build(l, r)
      end

      # A MEET: a data-bearing type refined by pure filters (a #where's
      # AttributeValueMatch, a #check Constraint, ...). Every side constrains the SAME
      # value and nothing converts, so the sides may be flattened and reordered freely,
      # which is what makes the partition sound.
      #
      # On DECODE the codec replaces the schema, so the refinements are the only
      # validation of the decoded value — keep them AFTER the conversion. On ENCODE the
      # value was already validated upstream and they would run on the encoded form, so
      # drop them.
      def visit_intersection(type, path)
        steps = flatten_intersection(type)
        refinements, data = steps.partition { |s| pure_refinement?(s) }
        # Multi-key `#where` resolves to a meet of AVMs only. Encode their base, as #visit does.
        if @direction == :encode && data.empty? && (avm = refinements.find { |s| s.is_a?(AttributeValueMatch) })
          return visit(avm.type, path)
        end

        rewritten = data.map { |d| visit(d, path) }
        return type if rewritten.each_with_index.all? { |r, i| r.equal?(data[i]) }

        ordered = @direction == :decode ? rewritten + refinements : rewritten
        ordered.reduce { |l, r| Conjunction.build(l, r) }
      end

      # Flattens MEETS ONLY. Descending through a composition here is what caused
      # a refinement to be lifted past a conversion — see #visit_composition.
      def flatten_intersection(type)
        type.children.flat_map { |c| c.is_a?(Intersection) ? flatten_intersection(c) : [c] }
      end

      # A PIPELINE (`And`): each step consumes what the previous one produced, so
      # position is meaning. Nothing may be flattened out of it, reordered, or
      # lifted — visit both sides IN PLACE.
      #
      # The meet treatment above must NOT be applied here. Doing so silently breaks
      # any refinement sitting BEFORE a conversion:
      # `Date.where(year: 2024) >> Date.transform(::String)` is
      # `And(Intersection(Date, AVM), Function)`, and flattening across the And puts
      # the `year` check last — after the Date has become a String, where it can
      # never pass, so the decoder rejects every input.
      #
      # A refinement child is left exactly where it is rather than visited: it
      # carries no encodable type (see #pure_refinement?), so the codec has nothing
      # to rewrite in it, and it validates whatever the step before it produced.
      #
      # DECODE rewrites AT MOST ONE data step — the first facing the wire. `And(a, b)`
      # feeds the input to `a`, and `b` receives what `a` produced, so once `a` accepts
      # the encoded form while still producing what it produced, `b` needs nothing.
      # Rewriting it too decodes twice: #bridge_input splices `b`'s own decode step in
      # front, the already-decoded value hits a step expecting the encoded form, and the
      # pipeline rejects everything. A step only counts as having consumed the wire if
      # its rewrite actually CHANGED it — or if it is a black box, which says the same
      # thing: what it hands on is unknown. `Types::Integer.generate { 1 }` is
      # `(opaque >> Integer)`, and rewriting that Integer into the codec's
      # `String -> Integer` step would feed it the generated Integer and reject
      # everything.
      #
      # ENCODE drops a refinement after a rewritten step: it would check the encoded
      # form, e.g. `Person.where(name:)` is `And(Person, AVM)`, and `name` would hit the Hash.
      def visit_composition(type, path)
        left, right = type.children
        l = pure_refinement?(left) ? left : visit(left, path)
        return l if @direction == :encode && pure_refinement?(right) && !l.equal?(left)

        r = pure_refinement?(right) || wire_consumed?(left, l) ? right : visit(right, path)

        l.equal?(left) && r.equal?(right) ? type : Conjunction.build(l, r)
      end

      # Encoding, nothing consumes a wire: every step is rewritten in place.
      def wire_consumed?(left, rewritten)
        return false unless @direction == :decode

        !rewritten.equal?(left) || opaque_step?(rewritten) || source_step?(rewritten)
      end

      # A pure refinement carries no encodable type — it filters the adjacent
      # type's values. A baseless Constraint refining a sibling qualifies, but a
      # base-type Constraint — `Types::Date` IS `Constraint(::Date)` — is data an
      # encoder must see (eg. in `Types::Date.where(year: ...)` ==
      # `And(Constraint(::Date), AVM)`), and so is a baseless Module gate, which
      # names a type rather than filtering one.
      #
      # `Any` is the TRIVIAL filter, so it qualifies too — but only ALONGSIDE a sibling
      # that carries a type; on its own it is still a leaf, and still an error. It gets
      # here from an opaque step's output slot, which is what `resolved_output` leaves
      # behind (`Integer.generate { 1 }` resolves to `(Any >> Integer)`): the value is
      # unknown until the Integer beside it vouches for it, and that is what to encode.
      def pure_refinement?(child)
        case child
        when AttributeValueMatch, ValueClass, Not, AnyClass then true
        when Constraint then child.base.nil? && !child.matcher.is_a?(::Module)
        else false
        end
      end

      # Recursive/self-referential types rewrite lazily: the memo ties the knot
      # (all references to one Deferred share one rewritten Deferred), and any
      # unmatched-type error inside the body surfaces at first resolution.
      def visit_deferred(type, path)
        @deferred_memo[type] ||= Deferred.new(-> { visit(type.type, path) })
      end

      def noop_or_fail(type, path)
        if noop?(type)
          return type if @direction == :decode

          # Encode: the value at this position is the type's OUTPUT — pass
          # that through, so a coercion field is not re-run on parsed values.
          out = Plumb::Subtyping.resolved_output(type)
          out.equal?(type) ? type : out
        else
          raise Plumb::TypeError,
                "cannot apply #{@codec.inspect} (#{@direction}) to #{@root.inspect}: " \
                "#{@codec.at_path(path)} (#{type.inspect}) matches no encoder and is not covered by its noop types. " \
                'Register an encoder for it, or declare it with .noop.'
        end
      end
    end

    # ------------------------------------------------------------------
    # Shared, format-neutral encoders — string representations standardized
    # by ISO 8601 (dates, times) and RFC 3986 (URIs) — registered by both
    # built-in codecs, and usable per-field in any schema. Their input types
    # carry `format:` metadata, so generated JSON Schemas describe the fields
    # as eg. `{type: "string", format: "date"}`.
    # ------------------------------------------------------------------

    TIME_EXPR = /\A\d{4}-\d{2}-\d{2}([T ]\d{2}:\d{2}(:\d{2})?(\.\d+)?(Z|[+-]\d{2}:?\d{2})?)?\z/
    # Scheme-prefixed URI strings, per RFC 3986 — URI.parse alone is too
    # permissive (a blank string is a valid URI).
    URI_EXPR = /\A[a-z][a-z0-9+\-.]*:/i
    # Decimal or scientific notation — Float#to_s emits scientific for very
    # small/large magnitudes ("1.0e-05"), so the input type must accept what
    # encode produces or a valid Float fails its own round-trip.
    FLOAT_EXPR = /\A-?\d+(\.\d+)?([eE][+-]?\d+)?\z/

    # Date <=> ISO 8601 date string ("2024-01-30").
    class DateEncoder < Encoder[Types::String[/\A\d{4}-\d{2}-\d{2}\z/].metadata(format: 'date') => Types::Date]
      def encode(date) = date.iso8601
      def decode(str) = ::Date.parse(str)
    end

    # Time <=> ISO 8601 date-time string ("2024-08-30T20:15:23.456789Z").
    #
    class TimeEncoder < Encoder[Types::String[TIME_EXPR].metadata(format: 'date-time') => Types::Time]
      def encode(time) = time.iso8601(6)
      def decode(str) = ::Time.parse(str)
    end

    # Symbol <=> String. Ruby data structures use Symbols for enum-ish
    # values (`status: :active`); the encoded form carries them as strings.
    # A narrowed field (`Types::Symbol[:draft, :published]`) keeps its check.
    class SymbolEncoder < Encoder[Types::String => Types::Symbol]
      def encode(sym) = sym.to_s
      def decode(str) = str.to_sym
    end

    # BigDecimal <=> canonical decimal string ("1.5"). A string, not a
    # number: decimals exist to avoid float precision loss, and JSON numbers
    # are floats. In Codec::JSON this also keeps Decimal fields from silently
    # noop-passing via the Numeric noop (a BigDecimal is not JSON-native).
    class DecimalEncoder < Encoder[Types::String[FLOAT_EXPR] => Types::Decimal]
      def encode(dec) = dec.to_s('F')
      def decode(str) = BigDecimal(str)
    end

    # URI <=> scheme-prefixed URI string. The narrower HTTP/File variants win
    # most-specific matching for fields typed as such; the produced value is
    # validated against the declared URI class.
    class URIEncoder < Encoder[Types::String[URI_EXPR].metadata(format: 'uri') => Types::URI::Generic]
      def encode(uri) = uri.to_s
      def decode(str) = ::URI.parse(str)
    end

    # Re-parameterized subclasses: same input type and methods, narrower
    # output — the produced URI is validated against the declared class.
    HTTPURIEncoder = URIEncoder[URIEncoder.input_type => Types::URI::HTTP]
    FileURIEncoder = URIEncoder[URIEncoder.input_type => Types::URI::File]

    # Range <=> a JSON object `{ from:, to:, exclusive: }`. Generic over the
    # range's member type: it matches ANY `Range[member]` (its output type is
    # the Range top), and #input_type_for builds the input from the matched
    # member — so a `Range[Date]` serializes its endpoints as ISO strings, a
    # `Range[Integer]` as JSON numbers, etc., because the codec rewrites those
    # member-typed `from`/`to` fields through itself. `from`/`to` are nullable
    # for beginless/endless ranges; `exclusive` records whether the end is
    # excluded (`1...5` vs `1..5`).
    class RangeEncoder < Encoder[
      Types::Hash[
        from: Types::Any.nullable,
        to: Types::Any.nullable,
        exclusive: Types::Boolean
      ] => Types::Range
    ]
      # Specialize the input to the matched range's member type. A non-Range
      # match (should not happen — only RangeClass is a subtype of the Range
      # top) falls back to the generic declared input.
      def self.input_type_for(matched)
        return input_type unless matched.is_a?(Plumb::RangeClass)

        member = matched.children.first
        Types::Hash[
          from: member.nullable,
          to: member.nullable,
          exclusive: Types::Boolean
        ]
      end

      def encode(range)
        { from: range.begin, to: range.end, exclusive: range.exclude_end? }
      end

      def decode(hash)
        ::Range.new(hash[:from], hash[:to], hash[:exclusive])
      end
    end

    # A base codec for JSON-like targets: the scalars native to JSON pass
    # through (structured containers are handled structurally by the rewrite;
    # the bare Hash/Array tops cover untyped ones), and Dates/Times/URIs map
    # to their standard string forms. Subclass it and register encoders:
    #
    #   class MyCodec < Plumb::Codec::JSON
    #     encoder MoneyEncoder
    #   end
    #
    # A subclass encoder for an equivalent type (eg. its own Date encoder)
    # takes precedence over the built-in one.
    class JSON < self
      noop Types::String, Types::Numeric, Types::Integer, Types::Float,
           Types::True, Types::False, Types::Nil,
           Types::Hash, Types::Array

      encoder DateEncoder, TimeEncoder, SymbolEncoder, DecimalEncoder
      encoder URIEncoder, HTTPURIEncoder, FileURIEncoder
      encoder RangeEncoder
    end

    # A base codec for string-based formats — HTML forms, query strings, CSV
    # cells — where EVERY value arrives as a string. Unlike Codec::JSON there
    # are almost no native scalars: strings pass through, untyped containers
    # recurse structurally (Rack-style nested params), and everything else
    # maps through an encoder whose input type is a strictly-patterned string.
    #
    #   Config = Types::Hash[port: Types::Integer, active: Types::Boolean, on: Types::Date]
    #   decoder, encoder = Plumb::Codec::Forms.for(Config)
    #   decoder.parse({ port: '80', active: '1', on: '2024-01-30' })
    #   # => { port: 80, active: true, on: Date(2024-01-30) }
    class Forms < self
      INTEGER_EXPR = /\A-?\d+\z/

      class IntegerEncoder < Encoder[Types::String[INTEGER_EXPR] => Integer]
        def encode(int) = int.to_s
        def decode(str) = str.to_i
      end

      class FloatEncoder < Encoder[Types::String[FLOAT_EXPR] => Float]
        def encode(float) = float.to_s
        def decode(str) = str.to_f
      end

      # For fields typed as the Numeric union. A more specific field (Integer,
      # Float, Decimal) picks its own encoder via most-specific matching.
      class NumericEncoder < Encoder[Types::String[FLOAT_EXPR] => Numeric]
        def encode(num) = num.is_a?(BigDecimal) ? num.to_s('F') : num.to_s
        # A fractional or scientific string is a Float; a plain integer literal
        # is an Integer ("1e20".to_i would wrongly be 1).
        def decode(str) = str.match?(/[.eE]/) ? str.to_f : str.to_i
      end

      # Booleans are two encoders: a field typed Types::Boolean is the
      # `True | False` union underneath, and each branch matches its own.
      class TrueEncoder < Encoder[(Types::String[/\Atrue\z/i] | '1') => Types::True]
        def encode(_bool) = 'true'
        def decode(_str) = true
      end

      class FalseEncoder < Encoder[(Types::String[/\Afalse\z/i] | '0') => Types::False]
        def encode(_bool) = 'false'
        def decode(_str) = false
      end

      # An empty or absent form field is nil — so `Types::Date | Types::Nil`
      # decodes '' AND a literal nil (valueless params, eg. Rack's
      # `parse_nested_query('x')`) to nil, and '2024-01-30' to a Date. The Nil
      # in the input is left as a literal acceptance during input rewriting (it
      # is noop-covered), not recursively re-encoded.
      class NilEncoder < Encoder[(Types::String[''] | Types::Nil) => Types::Nil]
        def encode(_nil) = ''
        def decode(_value) = nil
      end

      noop Types::String, Types::Nil, Types::Hash, Types::Array

      encoder IntegerEncoder, FloatEncoder, NumericEncoder
      encoder TrueEncoder, FalseEncoder, NilEncoder
      # Format-neutral string encoders, shared with Codec::JSON.
      encoder DateEncoder, TimeEncoder, SymbolEncoder, DecimalEncoder
      encoder URIEncoder, HTTPURIEncoder, FileURIEncoder
    end

    private

    def entry(key)
      read(key) || lazy_entry(key) || raise(NoEntryError, "no encoder/decoder registered for #{key}")
    end

    # Sealed, @entries can never change again, so reads need no synchronization —
    # the shared-global case is also the cheapest one.
    def read(key) = frozen? ? @entries[key] : @lock.synchronize { @entries[key] }

    # Fill in on demand, so an app need not enumerate every type it exchanges.
    # Only for keys that ARE types: an app-owned tag ('person.created') names
    # nothing the codec could compile, and still raises. Freezing is how an app
    # declares its set closed — a sealed registry never fills in.
    #
    # Keys match by value, so a type literal built fresh per call adds an entry
    # per call. Constants and classes are stable; sealing rules it out entirely.
    def lazy_entry(key)
      return nil if frozen? || !(key.is_a?(Composable) || key.is_a?(::Module))

      # Composed OUTSIDE the lock, as TypeCache does: holding it across a rewrite
      # would convoy every other thread's lookups behind one cold type. Racing
      # threads both compose; the rewrite is a pure function of the type, so the
      # loser's copy is equivalent and simply dropped.
      entry = build_entry(key)
      @lock.synchronize { @entries[key] ||= entry }
    end

    def build_entry(type)
      decoder, encoder = self.class.for(type)
      Entry.new(decoder:, encoder:)
    end
  end
end
