require "arrow-schema"
require "./predicate/column_path"
require "./predicate/moment"
require "./predicate/literal"

module Arrow
  # Binary comparison operator for pushdown predicates.
  enum PredicateOp : UInt8
    # Equal (`=`).
    Eq
    # Not equal (`!=`).
    Neq
    # Less than (`<`).
    Lt
    # Less than or equal (`<=`).
    Lte
    # Greater than (`>`).
    Gt
    # Greater than or equal (`>=`).
    Gte

    # Returns the logical negation of this comparison operator.
    def negate : PredicateOp
      case self
      when .eq?  then PredicateOp::Neq
      when .neq? then PredicateOp::Eq
      when .lt?  then PredicateOp::Gte
      when .lte? then PredicateOp::Gt
      when .gt?  then PredicateOp::Lte
      when .gte? then PredicateOp::Lt
      else            PredicateOp::Eq
      end
    end

    # Returns the operator with swapped operand order (e.g. `a < b` <=> `b > a`).
    def flip : PredicateOp
      case self
      when .eq?  then PredicateOp::Eq
      when .neq? then PredicateOp::Neq
      when .lt?  then PredicateOp::Gt
      when .lte? then PredicateOp::Gte
      when .gt?  then PredicateOp::Lt
      when .gte? then PredicateOp::Lte
      else            PredicateOp::Eq
      end
    end
  end

  # Canonical scalar literal type carried by `Arrow::Predicate` and column statistics.
  alias PredicateValue = Bool | Int8 | Int16 | Int32 | Int64 | UInt8 | UInt16 | UInt32 | UInt64 | Float32 | Float64 | Int128 | String | Bytes | Nil

  # Canonical pushdown predicate AST shared across Arrow file formats (Parquet,
  # ORC, Vortex, Avro, IPC) and table formats (Delta, Iceberg, DuckLake).
  #
  # ```
  # pred = Arrow::Predicate.gte("price", 10.0).and(
  #   Arrow::Predicate.in_list("region", ["us-east", "eu-west"])
  # )
  # pred.referenced_columns # => Set{"price", "region"}
  # ```
  class Predicate
    # Discriminant identifying the AST node variant of a `Predicate`.
    enum Kind : UInt8
      # Binary comparison between a column and a literal value (`col <op> value`).
      Compare
      # Set membership test (`col [NOT] IN (v1, v2, ...)`).
      InList
      # Null check (`col IS NULL`).
      IsNull
      # Non-null check (`col IS NOT NULL`).
      IsNotNull
      # Logical conjunction (`left AND right`).
      And
      # Logical disjunction (`left OR right`).
      Or
      # Logical negation (`NOT left`).
      Not
      # Constant unsatisfiable predicate (`FALSE`).
      AlwaysFalse
    end

    # Exact Float64 boundary values for `Int128::MIN` (-2^127) and `2^127`.
    private INT128_MIN_F64  = -170141183460469231731687303715884105728.0
    private TWO_POW_127_F64 =  170141183460469231731687303715884105728.0
    # All numbers of this many digits fit into an `Int128`.
    private MAX_INT128_DIGITS = 38

    # AST node variant (`Kind::Compare`, `Kind::InList`, `Kind::And`, etc.).
    getter kind : Kind
    # Target column name for leaf predicates (`Compare`, `InList`, `IsNull`, `IsNotNull`).
    getter column : String
    # Binary comparison operator for `Kind::Compare` predicates.
    getter op : PredicateOp
    # Right-hand scalar literal for `Kind::Compare` predicates.
    getter value : PredicateValue
    # Literal candidate list for `Kind::InList` predicates.
    getter values : Array(PredicateValue)?
    # Whether a `Kind::InList` predicate is negated (`NOT IN`).
    getter? negated : Bool
    # Left child operand for `And`, `Or`, and `Not` predicates.
    getter left : Predicate?
    # Right child operand for `And` and `Or` predicates.
    getter right : Predicate?

    # Creates a raw `Predicate` AST node. Prefer the factory helpers
    # (`.eq`, `.gt`, `.in_list`, `.is_null`, `.and`, `.or`, `.not`, `.always_false`).
    def initialize(
      @kind : Kind,
      @column : String = "",
      @op : PredicateOp = PredicateOp::Eq,
      @value : PredicateValue = nil,
      @values : Array(PredicateValue)? = nil,
      @negated : Bool = false,
      @left : Predicate? = nil,
      @right : Predicate? = nil,
    )
    end

    # Builds an equality predicate (`column = value`).
    def self.eq(column : String, value : PredicateValue) : Predicate
      new(Kind::Compare, column: column, op: PredicateOp::Eq, value: value)
    end

    # Builds an inequality predicate (`column != value`).
    def self.neq(column : String, value : PredicateValue) : Predicate
      new(Kind::Compare, column: column, op: PredicateOp::Neq, value: value)
    end

    # Builds a less-than predicate (`column < value`).
    def self.lt(column : String, value : PredicateValue) : Predicate
      new(Kind::Compare, column: column, op: PredicateOp::Lt, value: value)
    end

    # Builds a less-than-or-equal predicate (`column <= value`).
    def self.lte(column : String, value : PredicateValue) : Predicate
      new(Kind::Compare, column: column, op: PredicateOp::Lte, value: value)
    end

    # Builds a greater-than predicate (`column > value`).
    def self.gt(column : String, value : PredicateValue) : Predicate
      new(Kind::Compare, column: column, op: PredicateOp::Gt, value: value)
    end

    # Builds a greater-than-or-equal predicate (`column >= value`).
    def self.gte(column : String, value : PredicateValue) : Predicate
      new(Kind::Compare, column: column, op: PredicateOp::Gte, value: value)
    end

    # Builds a set-membership predicate (`column IN (values)` or `NOT IN` when `negated` is `true`).
    def self.in_list(column : String, values : Enumerable, negated : Bool = false) : Predicate
      list = Array(PredicateValue).new
      values.each do |v|
        pv : PredicateValue = v
        list << pv
      end
      new(Kind::InList, column: column, values: list, negated: negated)
    end

    # Builds a negated set-membership predicate (`column NOT IN (values)`).
    def self.not_in_list(column : String, values : Enumerable) : Predicate
      in_list(column, values, negated: true)
    end

    # Builds a null check predicate (`column IS NULL`).
    def self.is_null(column : String) : Predicate
      new(Kind::IsNull, column: column)
    end

    # Builds a non-null check predicate (`column IS NOT NULL`).
    def self.is_not_null(column : String) : Predicate
      new(Kind::IsNotNull, column: column)
    end

    # Builds a logical conjunction (`left AND right`).
    def self.and(left : Predicate, right : Predicate) : Predicate
      new(Kind::And, left: left, right: right)
    end

    # Builds a logical disjunction (`left OR right`).
    def self.or(left : Predicate, right : Predicate) : Predicate
      new(Kind::Or, left: left, right: right)
    end

    # Builds a logical negation (`NOT inner`).
    def self.not(inner : Predicate) : Predicate
      new(Kind::Not, left: inner)
    end

    # Builds a constant-false predicate that prunes every row group / file.
    def self.always_false : Predicate
      new(Kind::AlwaysFalse)
    end

    # Composes `self AND other`.
    def and(other : Predicate) : Predicate
      Predicate.and(self, other)
    end

    # Composes `self OR other`.
    def or(other : Predicate) : Predicate
      Predicate.or(self, other)
    end

    # Composes `NOT self`.
    def not : Predicate
      Predicate.not(self)
    end

    # Returns the set of all column names referenced by this predicate tree.
    def referenced_columns : Set(String)
      cols = Set(String).new
      collect_columns(cols)
      cols
    end

    # Collects all column names referenced across every predicate in `predicates`.
    def self.collect_columns(predicates : Enumerable(Predicate)) : Set(String)
      cols = Set(String).new
      predicates.each(&.collect_columns(cols))
      cols
    end

    # Appends all column names referenced by this predicate tree into `out_set`.
    def collect_columns(out_set : Set(String)) : Nil
      case @kind
      when .compare?, .in_list?, .is_null?, .is_not_null?
        out_set << @column unless @column.empty?
      when .and?, .or?
        @left.try(&.collect_columns(out_set))
        @right.try(&.collect_columns(out_set))
      when .not?
        @left.try(&.collect_columns(out_set))
      end
    end

    # Applies `#normalize_for_schema` to each of `predicates`, which are combined with AND.
    # Returns `predicates` itself, without allocating, when no rewrite is needed.
    def self.normalize_for_schema(
      predicates : Array(Predicate),
      schema : Arrow::Schema,
    ) : Array(Predicate)
      return predicates if predicates.empty?
      rewritten : Array(Predicate)? = nil
      predicates.each_with_index do |p, idx|
        np = p.normalize_for_schema(schema)
        if rewritten
          rewritten << np
        elsif !np.same?(p)
          arr = Array(Predicate).new(predicates.size)
          idx.times { |j| arr << predicates[j] }
          arr << np
          rewritten = arr
        end
      end
      rewritten || predicates
    end

    # Converts literals to the representation in which `schema`'s columns hold their values,
    # throughout the tree, so that statistics, partition values and rows all compare with them
    # directly. Returns `self` when no rewrite is needed. Converted are
    #
    # - text for `Date32`, `Date64`, `Time32`, `Time64` and `Timestamp` columns, to a number of
    #   the column's days or ticks;
    # - text and integers for decimal columns of any width, to the unscaled `Int128` at the
    #   scale of the column. An `Int128` literal already is one.
    #
    # An integer for a date, time or timestamp column counts the units of that column, and
    # floats stay floats. Dictionary and run-end encoded columns are treated like their values,
    # and fields of structs, such as `place.city`, like columns; see `ColumnPath`.
    #
    # A literal finer than the column's unit falls between two values, and one beyond the range
    # of the column, such as the year 9999 in nanoseconds, before the first or after the last.
    # Range comparisons are rewritten to the value next to it with the same meaning. `=`, `!=`
    # and `IN` have no equivalent and keep the literal.
    #
    # ```
    # schema = Arrow::Schema.new([Arrow::Field.new("price", Arrow::DataType.decimal64(9, 2))])
    # Arrow::Predicate.gte("price", 5).normalize_for_schema(schema)      # price >= 500 (unscaled)
    # Arrow::Predicate.lt("price", "4.999").normalize_for_schema(schema) # price <= 499 (unscaled)
    # ```
    def normalize_for_schema(schema : Arrow::Schema) : Predicate
      case @kind
      when .compare?
        return self unless Literal.convertible?(@value)
        data_type = ColumnPath.data_type?(@column, schema) || return self
        literal = Literal.convert?(@value, data_type) || return self
        op = literal.exact? ? @op : literal.range_op?(@op) || return self
        Predicate.new(@kind, column: @column, op: op, value: literal.value)
      when .in_list?
        vals = @values
        return self unless vals && !vals.empty?
        dt = ColumnPath.data_type?(@column, schema) || return self
        return self unless Literal.converts?(dt)
        rewritten_vals : Array(PredicateValue)? = nil
        vals.each_with_index do |v, i|
          literal = Literal.convert?(v, dt)
          changed = literal && literal.exact?
          nv = literal && changed ? literal.value : v
          if rewritten_vals
            rewritten_vals << nv
          elsif changed
            arr = Array(PredicateValue).new(vals.size)
            i.times { |j| arr << vals[j] }
            arr << nv
            rewritten_vals = arr
          end
        end
        return self unless rewritten_vals
        Predicate.new(@kind, column: @column, values: rewritten_vals, negated: @negated)
      when .and?
        l = @left
        r = @right
        return self unless l && r
        nl = l.normalize_for_schema(schema)
        nr = r.normalize_for_schema(schema)
        (nl.same?(l) && nr.same?(r)) ? self : Predicate.and(nl, nr)
      when .or?
        l = @left
        r = @right
        return self unless l && r
        nl = l.normalize_for_schema(schema)
        nr = r.normalize_for_schema(schema)
        (nl.same?(l) && nr.same?(r)) ? self : Predicate.or(nl, nr)
      when .not?
        inner = @left
        return self unless inner
        ni = inner.normalize_for_schema(schema)
        ni.same?(inner) ? self : Predicate.not(ni)
      else
        self
      end
    end

    # Returns `true` if `self` and `other` represent structurally identical predicate trees.
    def ==(other : Predicate) : Bool
      return true if same?(other)
      @kind == other.kind &&
        @column == other.column &&
        @op == other.op &&
        @value == other.value &&
        @values == other.values &&
        @negated == other.negated? &&
        @left == other.left &&
        @right == other.right
    end

    # Equal trees have equal hashes.
    def_hash @kind, @column, @op, @value, @values, @negated, @left, @right

    def to_s(io : IO) : Nil
      case @kind
      when .compare?
        op_s = case @op
               when .eq?  then "="
               when .neq? then "!="
               when .lt?  then "<"
               when .lte? then "<="
               when .gt?  then ">"
               when .gte? then ">="
               end
        io << @column << ' ' << op_s << ' ' << @value.inspect
      when .in_list?
        io << @column << (@negated ? " NOT IN (" : " IN (")
        if vals = @values
          vals.each_with_index do |v, i|
            io << ", " if i > 0
            io << v.inspect
          end
        end
        io << ')'
      when .is_null?
        io << @column << " IS NULL"
      when .is_not_null?
        io << @column << " IS NOT NULL"
      when .and?
        io << '(' << @left << " AND " << @right << ')'
      when .or?
        io << '(' << @left << " OR " << @right << ')'
      when .not?
        io << "NOT (" << @left << ')'
      when .always_false?
        io << "FALSE"
      end
    end

    # Exact total cross-type comparison between two `PredicateValue`s.
    #
    # Returns:
    # - `-1` if `a < b`
    # - `0` if `a == b`
    # - `1` if `a > b`
    # - `nil` if either operand is `nil`, `NaN`, or the types are incompatible
    #
    # Handles all signed/unsigned/128-bit integer and IEEE 754 float edge cases
    # without precision loss (e.g. `Int64::MAX` vs `2^63.0`, `(1 << 53) + 1` vs
    # `(1 << 53).to_f64`, negative signed vs large unsigned, `-0.0 == 0.0`).
    def self.compare_values(a : PredicateValue, b : PredicateValue) : Int32?
      return nil if a.nil? || b.nil?

      case a
      when Bool
        return nil unless b.is_a?(Bool)
        (a ? 1 : 0) <=> (b ? 1 : 0)
      when String
        case b
        when String then a <=> b
        when Bytes  then compare_bytes(a.to_slice, b)
        else             nil
        end
      when Bytes
        case b
        when Bytes  then compare_bytes(a, b)
        when String then compare_bytes(a, b.to_slice)
        else             nil
        end
      when Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Int128
        ai = a.to_i128
        case b
        when Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Int128
          ai <=> b.to_i128
        when Float32
          compare_int128_float64(ai, b.to_f64)
        when Float64
          compare_int128_float64(ai, b)
        else
          nil
        end
      when Float32, Float64
        af = a.to_f64
        return nil if af.nan?
        case b
        when Float32, Float64
          bf = b.to_f64
          return nil if bf.nan?
          af <=> bf
        when Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64, Int128
          if cmp = compare_int128_float64(b.to_i128, af)
            -cmp
          end
        else
          nil
        end
      else
        nil
      end
    end

    # Parses a string-encoded partition value (as stored in Delta, Iceberg, or
    # DuckLake metadata) into a typed `PredicateValue` matching `data_type`.
    # Returns `nil` when `raw` is `nil` or cannot be parsed as `data_type`.
    #
    # `Float16` values are read as `Float32`. Dates and times are numbers of the type's unit,
    # and decimals of any width unscaled `Int128`s, read with or without an exponent; a
    # `Decimal256` value beyond that range gives `nil`. For dictionary and run-end encoded types, the type of the values counts.
    def self.parse_partition_value(raw : String?, data_type : Arrow::DataType) : PredicateValue
      return nil if raw.nil?

      case data_type.kind
      when .null?
        nil
      when .boolean?
        case raw.downcase
        when "true"  then true
        when "false" then false
        else              nil
        end
      when .int8?        then raw.to_i8?
      when .int16?       then raw.to_i16?
      when .int32?       then raw.to_i32?
      when .int64?       then raw.to_i64?
      when .uint8?       then raw.to_u8?
      when .uint16?      then raw.to_u16?
      when .uint32?      then raw.to_u32?
      when .uint64?      then raw.to_u64?
      when .float16?     then Predicate.round_to_float16(raw.to_f64?)
      when .float32?     then raw.to_f32?
      when .float64?     then raw.to_f64?
      when .utf8_view?   then raw
      when .binary_view? then raw.to_slice
      when .date32?
        raw.to_i32? || Moment.parse?(raw).try(&.days)
      when .date64?
        raw.to_i64? || Moment.parse?(raw).try(&.local_ticks?(time_unit(data_type)))
      when .time32?
        raw.to_i32? || Moment.parse_time?(raw).try(&.local_ticks?(time_unit(data_type))).try(&.to_i32)
      when .time64?
        raw.to_i64? || Moment.parse_time?(raw).try(&.local_ticks?(time_unit(data_type)))
      when .timestamp?
        raw.to_i64? || Moment.parse?(raw).try(&.utc_ticks?(time_unit(data_type)))
      when .duration?
        raw.to_i64?
      when .decimal32?, .decimal64?, .decimal128?, .decimal256?
        parse_decimal_partition(raw, data_type.decimal_precision, data_type.decimal_scale)
      when .fixed_size_binary?
        raw.to_slice if raw.bytesize == data_type.fixed_byte_width
      when .dictionary?
        parse_partition_value(raw, data_type.dict_value_type)
      when .run_end_encoded?
        parse_partition_value(raw, data_type.run_value_type)
      else
        nil
      end
    end

    protected def self.time_unit(data_type : Arrow::DataType) : Arrow::TimeUnit
      data_type.kind.date64? ? Arrow::TimeUnit::Millisecond : data_type.time_unit || Arrow::TimeUnit::Nanosecond
    end

    # The nearest `Float16` as a `Float32`, which holds all of them.
    protected def self.round_to_float16(value : Float64?) : Float32?
      return nil if value.nil?
      magnitude = value.abs
      return value.to_f32! if magnitude.nan? || magnitude.infinite?
      # Halfway between the largest finite value and the next power of two rounds up.
      return value.sign * Float32::INFINITY if magnitude >= 65_520.0
      # Spacing of the values around `magnitude`: 11 significant bits, and none below 2^-24.
      exponent = magnitude < 2.0 ** -14 ? -14 : Math.ilogb(magnitude)
      step = 2.0 ** (exponent - 10)
      ((value / step).round(:ties_even) * step).to_f32
    end

    private def self.compare_bytes(a : Bytes, b : Bytes) : Int32
      min_len = a.size < b.size ? a.size : b.size
      if min_len > 0
        c = Arrow::AlignedLibC.memcmp(a.to_unsafe.as(Void*), b.to_unsafe.as(Void*), min_len.to_u64)
        return c < 0 ? -1 : 1 if c != 0
      end
      a.size <=> b.size
    end

    # Exact mathematical comparison between an arbitrary `Int128` `n` and a
    # `Float64` `f`. Returns `nil` for `NaN`, otherwise `-1`, `0`, or `1`.
    private def self.compare_int128_float64(n : Int128, f : Float64) : Int32?
      return nil if f.nan?
      return -1 if f == Float64::INFINITY || f >= TWO_POW_127_F64
      return 1 if f == -Float64::INFINITY || f < INT128_MIN_F64

      fl = f.floor
      fi = exact_floor_f64_to_i128(fl)
      if f == fl
        n <=> fi
      else
        # fl < f < fl + 1, so n is strictly less than f iff n <= fi.
        n <= fi ? -1 : 1
      end
    end

    # Converts an integer-valued `Float64` in `[-2^127, 2^127)` to its exact `Int128`.
    private def self.exact_floor_f64_to_i128(fl : Float64) : Int128
      return 0_i128 if fl == 0.0
      bits = fl.unsafe_as(UInt64)
      neg = (bits >> 63) != 0_u64
      exp = ((bits >> 52) & 0x7FF_u64).to_i32 - 1023
      return Int128::MIN if exp == 127

      mant = (bits & 0x000F_FFFF_FFFF_FFFF_u64) | 0x0010_0000_0000_0000_u64
      mag = if exp >= 52
              mant.to_u128 << (exp - 52)
            else
              mant.to_u128 >> (52 - exp)
            end
      neg ? (0_u128 &- mag).to_i128! : mag.to_i128!
    end

    private def self.parse_decimal_partition(raw : String, precision : UInt8, scale : Int8) : Int128?
      literal = Literal.unscaled?(raw.to_slice, scale.to_i32)
      return nil unless literal && literal.exact?
      value = literal.value.as(Int128)
      limit = 10_i128 ** Math.min(precision.to_i32, MAX_INT128_DIGITS)
      value if -limit < value < limit
    end
  end
end
