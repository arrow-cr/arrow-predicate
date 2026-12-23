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
