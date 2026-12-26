require "./spec_helper"

describe Arrow::PredicateOp do
  it "negates all comparison operators cleanly" do
    Arrow::PredicateOp::Eq.negate.should eq(Arrow::PredicateOp::Neq)
    Arrow::PredicateOp::Neq.negate.should eq(Arrow::PredicateOp::Eq)
    Arrow::PredicateOp::Lt.negate.should eq(Arrow::PredicateOp::Gte)
    Arrow::PredicateOp::Lte.negate.should eq(Arrow::PredicateOp::Gt)
    Arrow::PredicateOp::Gt.negate.should eq(Arrow::PredicateOp::Lte)
    Arrow::PredicateOp::Gte.negate.should eq(Arrow::PredicateOp::Lt)
  end

  it "flips comparison operators for swapped operands" do
    Arrow::PredicateOp::Eq.flip.should eq(Arrow::PredicateOp::Eq)
    Arrow::PredicateOp::Neq.flip.should eq(Arrow::PredicateOp::Neq)
    Arrow::PredicateOp::Lt.flip.should eq(Arrow::PredicateOp::Gt)
    Arrow::PredicateOp::Lte.flip.should eq(Arrow::PredicateOp::Gte)
    Arrow::PredicateOp::Gt.flip.should eq(Arrow::PredicateOp::Lt)
    Arrow::PredicateOp::Gte.flip.should eq(Arrow::PredicateOp::Lte)
  end
end

describe Arrow::Predicate do
  describe "constructors and combinators" do
    it "builds all comparison predicates" do
      p_eq = Arrow::Predicate.eq("id", 42_i64)
      p_eq.kind.should eq(Arrow::Predicate::Kind::Compare)
      p_eq.column.should eq("id")
      p_eq.op.should eq(Arrow::PredicateOp::Eq)
      p_eq.value.should eq(42_i64)

      Arrow::Predicate.neq("id", 1).op.should eq(Arrow::PredicateOp::Neq)
      Arrow::Predicate.lt("price", 9.99).op.should eq(Arrow::PredicateOp::Lt)
      Arrow::Predicate.lte("price", 9.99).op.should eq(Arrow::PredicateOp::Lte)
      Arrow::Predicate.gt("qty", 0_u32).op.should eq(Arrow::PredicateOp::Gt)
      Arrow::Predicate.gte("qty", 1_u32).op.should eq(Arrow::PredicateOp::Gte)
    end

    it "builds IN and NOT IN list predicates from typed arrays" do
      in_p = Arrow::Predicate.in_list("region", ["us", "eu"])
      in_p.kind.should eq(Arrow::Predicate::Kind::InList)
      in_p.column.should eq("region")
      in_p.negated?.should be_false
      in_p.values.should eq(["us", "eu"] of Arrow::PredicateValue)

      not_in_p = Arrow::Predicate.not_in_list("code", [1, 2, 3])
      not_in_p.kind.should eq(Arrow::Predicate::Kind::InList)
      not_in_p.negated?.should be_true
      not_in_p.values.should eq([1, 2, 3] of Arrow::PredicateValue)

      explicit_neg = Arrow::Predicate.in_list("code", [10_i64], negated: true)
      explicit_neg.negated?.should be_true
    end

    it "builds nullness, boolean combinator, and always_false predicates" do
      p_null = Arrow::Predicate.is_null("deleted_at")
      p_null.kind.should eq(Arrow::Predicate::Kind::IsNull)
      p_null.column.should eq("deleted_at")

      p_not_null = Arrow::Predicate.is_not_null("email")
      p_not_null.kind.should eq(Arrow::Predicate::Kind::IsNotNull)
      p_not_null.column.should eq("email")

      p_false = Arrow::Predicate.always_false
      p_false.kind.should eq(Arrow::Predicate::Kind::AlwaysFalse)

      combined = Arrow::Predicate.eq("a", 1).and(Arrow::Predicate.gt("b", 2).or(Arrow::Predicate.is_null("c"))).not
      combined.kind.should eq(Arrow::Predicate::Kind::Not)
      inner = combined.left.not_nil!
      inner.kind.should eq(Arrow::Predicate::Kind::And)
      inner.left.should eq(Arrow::Predicate.eq("a", 1))
      inner.right.not_nil!.kind.should eq(Arrow::Predicate::Kind::Or)
    end

    it "collects all referenced columns across nested predicates" do
      pred = Arrow::Predicate.eq("a", 1)
        .and(Arrow::Predicate.in_list("b", [1, 2]))
        .or(Arrow::Predicate.is_null("c").and(Arrow::Predicate.is_not_null("d")).not)
        .and(Arrow::Predicate.always_false)

      pred.referenced_columns.should eq(Set{"a", "b", "c", "d"})

      collected = Set{"existing"}
      pred.collect_columns(collected)
      collected.should eq(Set{"existing", "a", "b", "c", "d"})
    end

    it "collects columns across an Enumerable of predicates via .collect_columns" do
      Arrow::Predicate.collect_columns([] of Arrow::Predicate).should eq(Set(String).new)

      preds = [
        Arrow::Predicate.eq("id", 1_i64),
        Arrow::Predicate.in_list("region", ["us", "eu"]).or(Arrow::Predicate.is_null("deleted_at")),
        Arrow::Predicate.is_not_null("email").not,
        Arrow::Predicate.always_false,
      ]
      Arrow::Predicate.collect_columns(preds).should eq(Set{"id", "region", "deleted_at", "email"})

      tuple_preds = {Arrow::Predicate.gt("a", 1), Arrow::Predicate.lt("b", 2)}
      Arrow::Predicate.collect_columns(tuple_preds).should eq(Set{"a", "b"})
    end
  end

  describe "#normalize_for_schema and .normalize_for_schema" do
    schema = Arrow::Schema.new([
      Arrow::Field.new("id", Arrow::DataType.int64),
      Arrow::Field.new("name", Arrow::DataType.utf8_view),
      Arrow::Field.new("dt", Arrow::DataType.date32),
      Arrow::Field.new("ts_s", Arrow::DataType.timestamp(Arrow::TimeUnit::Second)),
      Arrow::Field.new("ts_ms", Arrow::DataType.timestamp(Arrow::TimeUnit::Millisecond)),
      Arrow::Field.new("ts_us", Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond)),
      Arrow::Field.new("ts_ns", Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond)),
    ])

    it "coerces ISO-8601 Date32 and Timestamp Compare literals cleanly" do
      d_pred = Arrow::Predicate.gte("dt", "2024-01-15")
      d_norm = d_pred.normalize_for_schema(schema)
      d_norm.should_not be(d_pred)
      d_norm.value.should eq(Arrow::Predicate.parse_partition_value("2024-01-15", Arrow::DataType.date32))
      d_norm.value.should be_a(Int32)

      # Epoch day integer strings also coerce to Int32
      d_int_str = Arrow::Predicate.eq("dt", "19737").normalize_for_schema(schema)
      d_int_str.value.should eq(19737_i32)

      # Already-typed Int32 returns self (zero-alloc fast path)
      d_already = Arrow::Predicate.eq("dt", 19737_i32)
      d_already.normalize_for_schema(schema).should be(d_already)

      # Unparseable string returns self unchanged
      d_bad = Arrow::Predicate.eq("dt", "not-a-date")
      d_bad.normalize_for_schema(schema).should be(d_bad)

      # Timestamps across all 4 Arrow::TimeUnits
      Arrow::Predicate.eq("ts_s", "1970-01-01T00:00:05Z").normalize_for_schema(schema).value.should eq(5_i64)
      Arrow::Predicate.gt("ts_ms", "1970-01-01 00:00:02").normalize_for_schema(schema).value.should eq(2_000_i64)
      Arrow::Predicate.lte("ts_us", "1970-01-01T00:00:01Z").normalize_for_schema(schema).value.should eq(1_000_000_i64)
      Arrow::Predicate.lt("ts_ns", "1970-01-01T00:00:01.000000005Z").normalize_for_schema(schema).value.should eq(1_000_000_005_i64)
    end

    it "coerces InList and NotInList literals on Date32 and Timestamp columns" do
      jan1 = Arrow::Predicate.parse_partition_value("2024-01-01", Arrow::DataType.date32).as(Int32)
      jan2 = Arrow::Predicate.parse_partition_value("2024-01-02", Arrow::DataType.date32).as(Int32)

      in_pred = Arrow::Predicate.in_list("dt", ["2024-01-01", jan2, "bad-date"] of Arrow::PredicateValue)
      in_norm = in_pred.normalize_for_schema(schema)
      in_norm.negated?.should be_false
      in_norm.values.should eq([jan1, jan2, "bad-date"] of Arrow::PredicateValue)

      not_in = Arrow::Predicate.not_in_list("ts_s", ["1970-01-01T00:00:05Z", "1970-01-01T00:00:10Z"])
      not_in_norm = not_in.normalize_for_schema(schema)
      not_in_norm.negated?.should be_true
      not_in_norm.values.should eq([5_i64, 10_i64] of Arrow::PredicateValue)

      # Already integer list returns self unchanged
      already_in = Arrow::Predicate.in_list("dt", [jan1, jan2])
      already_in.normalize_for_schema(schema).should be(already_in)
    end

    it "keeps the meaning of a literal finer than the timestamp unit" do
      # 5.5 s lies between ticks 5 and 6.
      lit = "1970-01-01T00:00:05.5Z"
      rewritten = {
        Arrow::Predicate.lt("ts_s", lit)  => Arrow::Predicate.lte("ts_s", 5_i64),
        Arrow::Predicate.lte("ts_s", lit) => Arrow::Predicate.lte("ts_s", 5_i64),
        Arrow::Predicate.gt("ts_s", lit)  => Arrow::Predicate.gt("ts_s", 5_i64),
        Arrow::Predicate.gte("ts_s", lit) => Arrow::Predicate.gt("ts_s", 5_i64),
      }
      rewritten.each do |from, to|
        from.normalize_for_schema(schema).should eq(to)
        from.not.normalize_for_schema(schema).should eq(to.not)
      end

      # Neither does a time of day fit a date.
      Arrow::Predicate.lt("dt", "1970-01-03 12:00:00").normalize_for_schema(schema).should eq(Arrow::Predicate.lte("dt", 2_i32))
      Arrow::Predicate.gte("dt", "1970-01-03 12:00:00").normalize_for_schema(schema).should eq(Arrow::Predicate.gt("dt", 2_i32))
      Arrow::Predicate.lt("dt", "1970-01-03 00:00:00").normalize_for_schema(schema).should eq(Arrow::Predicate.lt("dt", 2_i32))
      same_day = Arrow::Predicate.eq("dt", "1970-01-03 12:00:00")
      same_day.normalize_for_schema(schema).should be(same_day)
      Arrow::Predicate.lt("ts_ns", "1970-01-01 00:00:00.0000000051").normalize_for_schema(schema).should eq(Arrow::Predicate.lte("ts_ns", 5_i64))

      # No tick equals the literal, so there is no value to rewrite it to.
      eq = Arrow::Predicate.eq("ts_s", lit)
      eq.normalize_for_schema(schema).should be(eq)
      neq = Arrow::Predicate.neq("ts_s", lit)
      neq.normalize_for_schema(schema).should be(neq)
      list = Arrow::Predicate.in_list("ts_s", [lit, "1970-01-01T00:00:07Z"])
      list.normalize_for_schema(schema).values.should eq([lit, 7_i64] of Arrow::PredicateValue)

      before_epoch = Arrow::Predicate.lt("ts_ms", "1969-12-31T23:59:59.9995Z")
      before_epoch.normalize_for_schema(schema).should eq(Arrow::Predicate.lte("ts_ms", -1_i64))
      Arrow::Predicate.eq("ts_ms", lit).normalize_for_schema(schema).value.should eq(5_500_i64)
    end

    it "normalizes recursively through And, Or, and Not while preserving identity when unchanged" do
      p_unchanged = Arrow::Predicate.eq("id", 42_i64)
        .and(Arrow::Predicate.eq("name", "2024-01-15"))
        .or(Arrow::Predicate.eq("unknown_col", "2024-01-15").not)
        .and(Arrow::Predicate.is_null("dt"))
        .and(Arrow::Predicate.is_not_null("ts_s"))
        .and(Arrow::Predicate.always_false)
      p_unchanged.normalize_for_schema(schema).should be(p_unchanged)

      nested = Arrow::Predicate.eq("id", 1_i64)
        .and(
          Arrow::Predicate.gte("dt", "1970-01-02")
            .or(Arrow::Predicate.eq("ts_s", "1970-01-01T00:00:05Z").not)
        )
      norm = nested.normalize_for_schema(schema)
      norm.should_not be(nested)
      norm.left.should be(nested.left)
      right_or = norm.right.not_nil!
      right_or.left.not_nil!.value.should eq(1_i32)
      right_or.right.not_nil!.left.not_nil!.value.should eq(5_i64)
    end

    it "provides zero-alloc array fast path in .normalize_for_schema" do
      empty = [] of Arrow::Predicate
      Arrow::Predicate.normalize_for_schema(empty, schema).should be(empty)

      no_change = [Arrow::Predicate.eq("id", 10_i64), Arrow::Predicate.eq("name", "2024-01-01")]
      Arrow::Predicate.normalize_for_schema(no_change, schema).should be(no_change)

      p0 = Arrow::Predicate.eq("id", 10_i64)
      p1 = Arrow::Predicate.eq("dt", "1970-01-02")
      p2 = Arrow::Predicate.eq("name", "alice")
      mixed = [p0, p1, p2]
      normalized = Arrow::Predicate.normalize_for_schema(mixed, schema)
      normalized.should_not be(mixed)
      normalized.size.should eq(3)
      normalized[0].should be(p0)
      normalized[1].value.should eq(1_i32)
      normalized[2].should be(p2)
    end
  end

  describe ".compare_values" do
    it "returns nil for nil operands, NaN, and incompatible types" do
      Arrow::Predicate.compare_values(nil, 1).should be_nil
      Arrow::Predicate.compare_values(1, nil).should be_nil
      Arrow::Predicate.compare_values(nil, nil).should be_nil
      Arrow::Predicate.compare_values(Float64::NAN, 1.0).should be_nil
      Arrow::Predicate.compare_values(1, Float32::NAN).should be_nil
      Arrow::Predicate.compare_values(Float64::NAN, Float64::NAN).should be_nil
      Arrow::Predicate.compare_values("1", 1).should be_nil
      Arrow::Predicate.compare_values(true, 1).should be_nil
      Arrow::Predicate.compare_values(false, "false").should be_nil
    end

    it "compares booleans" do
      Arrow::Predicate.compare_values(false, true).should eq(-1)
      Arrow::Predicate.compare_values(true, false).should eq(1)
      Arrow::Predicate.compare_values(true, true).should eq(0)
      Arrow::Predicate.compare_values(false, false).should eq(0)
    end

    it "compares strings and bytes lexicographically including cross-type" do
      Arrow::Predicate.compare_values("abc", "abd").should eq(-1)
      Arrow::Predicate.compare_values("abc", "abc").should eq(0)
      Arrow::Predicate.compare_values("b", "aa").should eq(1)
      Arrow::Predicate.compare_values(Bytes[1, 2], Bytes[1, 2, 0]).should eq(-1)
      Arrow::Predicate.compare_values(Bytes[0xFF], Bytes[0x01]).should eq(1)
      Arrow::Predicate.compare_values("hello", "hello".to_slice).should eq(0)
      Arrow::Predicate.compare_values("hell".to_slice, "hello").should eq(-1)
    end

    it "compares signed, unsigned, and Int128 integers accurately without overflow" do
      Arrow::Predicate.compare_values(-1_i8, 0_u8).should eq(-1)
      Arrow::Predicate.compare_values(Int64::MIN, UInt64::MAX).should eq(-1)
      Arrow::Predicate.compare_values(UInt64::MAX, Int64::MAX).should eq(1)
      Arrow::Predicate.compare_values(Int64::MAX, Int64::MAX.to_u64).should eq(0)
      Arrow::Predicate.compare_values(Int128::MIN, Int64::MIN).should eq(-1)
      Arrow::Predicate.compare_values(Int128::MAX, UInt64::MAX).should eq(1)
      Arrow::Predicate.compare_values(42_i16, 42_u32).should eq(0)
    end

    it "compares floats including -0.0, +0.0, and infinities" do
      Arrow::Predicate.compare_values(-0.0, 0.0).should eq(0)
      Arrow::Predicate.compare_values(1.5_f32, 1.5_f64).should eq(0)
      Arrow::Predicate.compare_values(-Float64::INFINITY, Float64::INFINITY).should eq(-1)
      Arrow::Predicate.compare_values(Float64::INFINITY, Float64::INFINITY).should eq(0)
    end

    it "compares integers and floats with exact precision at 2^53, 2^63, and 2^127 boundaries" do
      # Exact beyond 53-bit Float64 mantissa precision
      two_53 = 1_i64 << 53
      Arrow::Predicate.compare_values(two_53, two_53.to_f64).should eq(0)
      Arrow::Predicate.compare_values(two_53 + 1, two_53.to_f64).should eq(1)
      Arrow::Predicate.compare_values(two_53 - 1, two_53.to_f64).should eq(-1)
      Arrow::Predicate.compare_values(two_53.to_f64, two_53 + 1).should eq(-1)

      # Exact at Int64::MAX vs 2^63.0
      two_63_f = 9223372036854775808.0
      Arrow::Predicate.compare_values(Int64::MAX, two_63_f).should eq(-1)
      Arrow::Predicate.compare_values(two_63_f, Int64::MAX).should eq(1)
      Arrow::Predicate.compare_values(Int64::MAX.to_u64 + 1_u64, two_63_f).should eq(0)

      # Fractional floats around integers (positive and negative)
      Arrow::Predicate.compare_values(0_i64, 0.5).should eq(-1)
      Arrow::Predicate.compare_values(0_i64, -0.5).should eq(1)
      Arrow::Predicate.compare_values(-1_i64, -0.5).should eq(-1)
      Arrow::Predicate.compare_values(-1_i64, -1.5).should eq(1)
      Arrow::Predicate.compare_values(0_i64, -0.0).should eq(0)

      # Int128 extremes vs Float64
      Arrow::Predicate.compare_values(Int128::MIN, -170141183460469231731687303715884105728.0).should eq(0)
      Arrow::Predicate.compare_values(Int128::MIN, -1.0e39).should eq(1)
      Arrow::Predicate.compare_values(Int128::MAX, 170141183460469231731687303715884105728.0).should eq(-1)
      Arrow::Predicate.compare_values(Int128::MAX, Float64::INFINITY).should eq(-1)
      Arrow::Predicate.compare_values(Int128::MIN, -Float64::INFINITY).should eq(1)
    end
  end

  describe ".parse_partition_value" do
    it "reads the forms in which engines write a timestamp" do
      type = Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond)
      noon = Time.utc(2024, 5, 6, 12, 0, 0).to_unix * 1_000_000
      {
        "2024-05-06 12:00:00"               => noon,
        "2024-05-06T12:00:00Z"              => noon,
        "2024-05-06 12:00:00 UTC"           => noon,
        "2024-05-06 12:00"                  => noon,
        "2024-05-06 12:00:00.25"            => noon + 250_000,
        "2024-05-06 12:00:00,000001"        => noon + 1,
        "2024-05-06 12:00:00.1234567891234" => noon + 123_456,
        "2024-05-06 14:00:00+02"            => noon,
        "2024-05-06 06:30:00-0530"          => noon,
        "2024-05-06T14:00:00.5+02:00"       => noon + 500_000,
        "2024-05-06 12:19:32+00:19:32"      => noon,
        "2024-05-06"                        => noon - 43_200_000_000,
        "20240506T120000Z"                  => noon,
        "20240506T1200"                     => noon,
        "2024-W19-1T12:00:00Z"              => noon,
        "2024-127T12:00"                    => noon,
        "2024-05-06T12:00.5Z"               => noon + 30_000_000,
      }.each do |text, ticks|
        {text, Arrow::Predicate.parse_partition_value(text, type)}.should eq({text, ticks})
        day = Arrow::Predicate.parse_partition_value(text, Arrow::DataType.date32)
        {text, day}.should eq({text, 19_849})
      end
      Arrow::Predicate.parse_partition_value("0001-01-01", Arrow::DataType.date32).should eq(-719_162)
      Arrow::Predicate.parse_partition_value("9999-12-31", Arrow::DataType.date32).should eq(2_932_896)
      Arrow::Predicate.parse_partition_value("2000-02-29", Arrow::DataType.date32).should eq(11_016)
    end

    it "takes text for a date or timestamp only as a whole" do
      [
        "", "2024", "2024-02-30", "2023-02-29", "2024-13-01", "0000-01-01", "2024-01-00",
        "2024-05-06x", "0044-03-15 (BC)", "2024-05-06 12:00:00 (BC)", "2024-05-06 24:00:01",
        "2024-05-06 12:60:00", "2024-05-06 12:00:00+1:00", "2024-05-06 12:00:00 CET",
        "2024-05-06 12:00:00.", "2024-05-0612:00:00", "20240506T120000-29:59", "2024-W53-1", "2024-W00-1", "2024-W19-8", "2023-366",
        "2024-367", " 2024-05-06", "infinity", "2024-05-06 12:00:00Z\0",
      ].each do |text|
        types = [Arrow::DataType.date32] + Arrow::TimeUnit.values.map { |unit| Arrow::DataType.timestamp(unit) }
        types.each do |type|
          value = Arrow::Predicate.parse_partition_value(text, type)
          next if text == "2024" && value == 2024 # a number of days or ticks
          {text, value}.should eq({text, nil})
        end
      end
    end

    it "parses primitive, string, binary, temporal, and decimal partition values" do
      Arrow::Predicate.parse_partition_value(nil, Arrow::DataType.int64).should be_nil
      Arrow::Predicate.parse_partition_value("true", Arrow::DataType.boolean).should eq(true)
      Arrow::Predicate.parse_partition_value("FALSE", Arrow::DataType.boolean).should eq(false)
      Arrow::Predicate.parse_partition_value("invalid", Arrow::DataType.boolean).should be_nil

      Arrow::Predicate.parse_partition_value("-12", Arrow::DataType.int8).should eq(-12_i8)
      Arrow::Predicate.parse_partition_value("1024", Arrow::DataType.int16).should eq(1024_i16)
      Arrow::Predicate.parse_partition_value("42", Arrow::DataType.int32).should eq(42_i32)
      Arrow::Predicate.parse_partition_value("9000000000", Arrow::DataType.int64).should eq(9000000000_i64)
      Arrow::Predicate.parse_partition_value("255", Arrow::DataType.uint8).should eq(255_u8)
      Arrow::Predicate.parse_partition_value("65535", Arrow::DataType.uint16).should eq(65535_u16)
      Arrow::Predicate.parse_partition_value("4000000000", Arrow::DataType.uint32).should eq(4000000000_u32)
      Arrow::Predicate.parse_partition_value("18446744073709551615", Arrow::DataType.uint64).should eq(UInt64::MAX)

      Arrow::Predicate.parse_partition_value("3.5", Arrow::DataType.float32).should eq(3.5_f32)
      Arrow::Predicate.parse_partition_value("3.14159", Arrow::DataType.float64).should eq(3.14159_f64)
      Arrow::Predicate.parse_partition_value("us-east", Arrow::DataType.utf8_view).should eq("us-east")
      Arrow::Predicate.parse_partition_value("raw", Arrow::DataType.binary_view).should eq("raw".to_slice)

      # Date32: both ISO date and integer epoch days
      Arrow::Predicate.parse_partition_value("1970-01-02", Arrow::DataType.date32).should eq(1_i32)
      Arrow::Predicate.parse_partition_value("1969-12-31", Arrow::DataType.date32).should eq(-1_i32)
      Arrow::Predicate.parse_partition_value("19737", Arrow::DataType.date32).should eq(19737_i32)
      Arrow::Predicate.parse_partition_value("not-a-date", Arrow::DataType.date32).should be_nil

      # Timestamp: ISO-8601 and integer ticks
      Arrow::Predicate.parse_partition_value("1970-01-01T00:00:05Z", Arrow::DataType.timestamp(Arrow::TimeUnit::Second)).should eq(5_i64)
      Arrow::Predicate.parse_partition_value("1970-01-01 00:00:02", Arrow::DataType.timestamp(Arrow::TimeUnit::Millisecond)).should eq(2_000_i64)
      Arrow::Predicate.parse_partition_value("123456", Arrow::DataType.timestamp(Arrow::TimeUnit::Microsecond)).should eq(123456_i64)

      # Decimal128
      Arrow::Predicate.parse_partition_value("-123.45", Arrow::DataType.decimal128(10, 2)).should eq(-12345_i128)
      Arrow::Predicate.parse_partition_value("100", Arrow::DataType.decimal128(10, 2)).should eq(10000_i128)
      Arrow::Predicate.parse_partition_value("123.456", Arrow::DataType.decimal128(10, 2)).should be_nil
      Arrow::Predicate.parse_partition_value("1200", Arrow::DataType.decimal128(10, -2)).should eq(12_i128)
      Arrow::Predicate.parse_partition_value("1250", Arrow::DataType.decimal128(10, -2)).should be_nil

      # Empty string & null/duration
      Arrow::Predicate.parse_partition_value("", Arrow::DataType.utf8_view).should eq("")
      Arrow::Predicate.parse_partition_value("", Arrow::DataType.int64).should be_nil
      Arrow::Predicate.parse_partition_value("500", Arrow::DataType.duration).should eq(500_i64)
      Arrow::Predicate.parse_partition_value("anything", Arrow::DataType.null).should be_nil
      Arrow::Predicate.parse_partition_value("1970-01-01T00:00:01.000000005Z", Arrow::DataType.timestamp(Arrow::TimeUnit::Nanosecond)).should eq(1_000_000_005_i64)
    end
  end

  describe "equality and formatting" do
    it "supports structural equality and human-readable to_s" do
      p1 = Arrow::Predicate.eq("x", 1).and(Arrow::Predicate.not_in_list("y", ["a", "b"]))
      p2 = Arrow::Predicate.eq("x", 1).and(Arrow::Predicate.not_in_list("y", ["a", "b"]))
      p3 = Arrow::Predicate.eq("x", 2)

      p1.should eq(p2)
      p1.should_not eq(p3)
      p1.to_s.should eq(%((x = 1 AND y NOT IN ("a", "b"))))
      Arrow::Predicate.is_null("a").to_s.should eq("a IS NULL")
      Arrow::Predicate.is_not_null("a").to_s.should eq("a IS NOT NULL")
      Arrow::Predicate.always_false.to_s.should eq("FALSE")
      Arrow::Predicate.lt("z", 5).not.to_s.should eq("NOT (z < 5)")
    end
  end
end

describe Arrow::Predicate::ColumnPath do
  int = Arrow::DataType.int64
  money = Arrow::DataType.decimal64(9, 2)
  inner = Arrow::DataType.struct_type([Arrow::Field.new("x", money, nullable: false), Arrow::Field.new("y.z", int)])
  schema = Arrow::Schema.new([
    Arrow::Field.new("s", Arrow::DataType.struct_type([Arrow::Field.new("t", inner, nullable: false), Arrow::Field.new("t.x", int), Arrow::Field.new("x", int)]), nullable: false),
    Arrow::Field.new("s.x", Arrow::DataType.utf8_view),
    Arrow::Field.new("n", inner),
    Arrow::Field.new("l", Arrow::DataType.list(inner)),
  ])

  it "finds columns and fields of structs by name" do
    {
      "n.x"     => {["n", "x"], money, true},
      "n.y.z"   => {["n", "y.z"], int, true},
      "s.t.y.z" => {["s", "t", "y.z"], int, true},
      # A column comes first.
      "s.x" => {["s.x"], Arrow::DataType.utf8_view, true},
    }.each do |name, (names, type, nullable)|
      found = Arrow::Predicate::ColumnPath.find?(name, schema).not_nil!
      {found.names, found.data_type, found.nullable?}.should eq({names, type, nullable})
      Arrow::Predicate::ColumnPath.data_type?(name, schema).should eq(type)
    end
    # Two ways, lists, and nothing at all.
    {"s.t.x", "l.x", "l.element.x", "n.", ".", "n.x.", "x", "n.a", ""}.each do |name|
      Arrow::Predicate::ColumnPath.find?(name, schema).should be_nil
      Arrow::Predicate::ColumnPath.data_type?(name, schema).should be_nil
    end
    required = Arrow::Schema.new([Arrow::Field.new("n", inner, nullable: false)])
    Arrow::Predicate::ColumnPath.find?("n.x", required).not_nil!.nullable?.should be_false
  end

  it "gives literals the type of a field" do
    Arrow::Predicate.lt("n.x", "4.999").normalize_for_schema(schema).should eq(Arrow::Predicate.lte("n.x", 499_i128))
    Arrow::Predicate.in_list("n.x", [5]).normalize_for_schema(schema).should eq(Arrow::Predicate.in_list("n.x", [500_i128]))
    unknown = Arrow::Predicate.eq("s.t.x", 5)
    unknown.normalize_for_schema(schema).should be(unknown)
  end
end
