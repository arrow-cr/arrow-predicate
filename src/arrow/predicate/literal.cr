module Arrow
  class Predicate
    # A literal in the representation in which a column holds its values.
    #
    # If the literal is no value of the column's type, it is not `#exact?` and `#value` is the
    # next one below it, or the least there is, if that is `#above?` the literal.
    # :nodoc:
    struct Literal
      getter value : PredicateValue
      getter? exact : Bool
      getter? above : Bool

      def initialize(@value, @exact = true, @above = false)
      end

      # Whether there are literals that are converted for a column of `data_type`.
      @[AlwaysInline]
      def self.converts?(data_type : Arrow::DataType) : Bool
        case data_type.kind
        when .date32?, .date64?, .time32?, .time64?, .timestamp?,
             .decimal32?, .decimal64?, .decimal128?, .decimal256?
          true
        when .dictionary?      then converts?(data_type.dict_value_type)
        when .run_end_encoded? then converts?(data_type.run_value_type)
        else                        false
        end
      end

      # Whether there are types for which `value` is converted.
      @[AlwaysInline]
      def self.convertible?(value : PredicateValue) : Bool
        case value
        when Int128         then false
        when String, Number then !value.is_a?(Float32 | Float64)
        else                     false
        end
      end

      # Converts `value` for a column of `data_type`, or returns `nil` if it stays as it is.
      # See `Predicate#normalize_for_schema`.
      def self.convert?(value : PredicateValue, data_type : Arrow::DataType) : Literal?
        return nil unless convertible?(value)
        case data_type.kind
        when .dictionary?      then convert?(value, data_type.dict_value_type)
        when .run_end_encoded? then convert?(value, data_type.run_value_type)
        when .date32?, .date64?, .time32?, .time64?, .timestamp?
          temporal?(value, data_type) if value.is_a?(String)
        when .decimal32?, .decimal64?, .decimal128?, .decimal256?
          decimal?(value, data_type)
        end
      end

      # The comparison that relates the same values to `#value` as `op` does to the literal
      # next to it, or `nil` if there is none.
      def range_op?(op : PredicateOp) : PredicateOp?
        case op
        in .lt?, .lte? then above? ? PredicateOp::Lt : PredicateOp::Lte
        in .gt?, .gte? then above? ? PredicateOp::Gte : PredicateOp::Gt
        in .eq?, .neq? then nil
        end
      end

      private def self.temporal?(text : String, data_type : Arrow::DataType) : Literal?
        value = Predicate.parse_partition_value(text, data_type)
        return value.nil? ? nil : new(value) if text.to_i64?
        moment = data_type.time? ? Moment.parse_time?(text) : Moment.parse?(text)
        return nil unless moment
        # A point in time that the unit of the column does not reach.
        return moment.utc_seconds < 0 ? new(Int64::MIN, exact: false, above: true) : new(Int64::MAX, exact: false) if value.nil?
        new(value, exact: data_type.kind.date32? ? moment.whole_days? : moment.whole_ticks?(Predicate.time_unit(data_type)))
      end

      private def self.decimal?(value : PredicateValue, data_type : Arrow::DataType) : Literal?
        scale = data_type.decimal_scale.to_i32
        literal = case value
                  when String then unscaled?(value.to_slice, scale)
                  when Int    then 0 <= scale <= 18 ? new(value.to_i128 * 10_i128 ** scale) : unscaled?(value.to_s.to_slice, scale)
                  end
        return literal unless literal && data_type.kind.decimal256?
        # Where the limits stand for anything beyond them, `Decimal256` still has values.
        literal unless literal.value.in?(Int128::MIN, Int128::MAX)
      end

      # Reads `[+-]digits[.digits][e[+-]digits]` as a multiple of `10 ** -scale`. Numbers beyond
      # an `Int128`, which no decimal of up to 38 digits reaches, give its limits.
      protected def self.unscaled?(text : Bytes, scale : Int32) : Literal?
        while (last = text.last?) && last.unsafe_chr.ascii_whitespace?
          text = text[0, text.size - 1]
        end
        while (first = text.first?) && first.unsafe_chr.ascii_whitespace?
          text += 1
        end
        negative = text.first? == '-'.ord
        text += 1 if negative || text.first? == '+'.ord

        exponent = scale
        if mark = text.index(&.unsafe_chr.in?('e', 'E'))
          power = String.new(text + (mark + 1)).to_i32?(whitespace: false) || return nil
          return nil unless -100_000 <= power <= 100_000
          exponent += power
          text = text[0, mark]
        end
        point = text.index('.'.ord.to_u8)
        exponent -= text.size - point - 1 if point
        digits = text.size - (point ? 1 : 0)
        return nil if digits == 0 || !text.each_with_index.all? { |byte, index| index == point || byte.unsafe_chr.ascii_number? }

        magnitude = 0_u128
        rest = false
        # Digits that count at least one unscaled unit.
        whole = digits + exponent
        position = 0
        text.each_with_index do |byte, index|
          next if index == point
          digit = byte - '0'.ord
          if position < whole
            return limit(negative) if magnitude > MAX_BEFORE_DIGIT
            magnitude = magnitude * 10 + digit
          else
            rest ||= digit > 0
          end
          position += 1
        end
        if magnitude > 0
          (whole - digits).times do
            return limit(negative) if magnitude > MAX_BEFORE_DIGIT
            magnitude *= 10
          end
        end
        return limit(negative) if magnitude >= Int128::MAX

        value = negative ? -magnitude.to_i128 : magnitude.to_i128
        value -= 1 if negative && rest
        new(value, exact: !rest)
      end

      private MAX_BEFORE_DIGIT = Int128::MAX.to_u128 // 10

      private def self.limit(negative : Bool) : Literal
        new(negative ? Int128::MIN : Int128::MAX)
      end
    end
  end
end
