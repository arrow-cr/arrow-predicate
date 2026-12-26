require "./spec_helper"

private alias P = Arrow::Predicate
private alias T = Arrow::DataType
private alias Unit = Arrow::TimeUnit

private def normalize(predicate : P, type : T) : P
  predicate.normalize_for_schema(Arrow::Schema.new([Arrow::Field.new("x", type)]))
end

private def decimals(scale : Int32) : Array(T)
  [T.decimal32(9, scale), T.decimal64(18, scale), T.decimal128(38, scale), T.decimal256(76, scale)]
end

describe "Arrow::Predicate literals" do
  it "converts dates and times to the unit of the column" do
    {
      {T.date32, "2024-01-15", 19_737_i32},
      {T.date64, "2024-01-15", 19_737_i64 * 86_400_000},
      {T.date64, "1970-01-01 00:00:00.250", 250_i64},
      {T.date64, "1969-12-31T00:00:00+05:00", -86_400_000_i64},
      {T.time32(Unit::Second), "01:02:03", 3_723_i32},
      {T.time32(Unit::Millisecond), "01:02:03.5", 3_723_500_i32},
      {T.time64(Unit::Microsecond), "23:59:59.999999", 86_399_999_999_i64},
      {T.time64(Unit::Nanosecond), "00:00", 0_i64},
      {T.time64(Unit::Nanosecond), "00:00:00.000000001", 1_i64},
      {T.time64(Unit::Nanosecond), "17", 17_i64},
      {T.dictionary(value_type: T.time32(Unit::Second)), "00:01", 60_i32},
      {T.run_end_encoded(T.date32), "1970-01-02", 1_i32},
    }.each do |type, text, value|
      {type, text, normalize(P.eq("x", text), type).value}.should eq({type, text, value})
      P.parse_partition_value(text, type).should eq(value)
    end
  end

  it "leaves text that is no value of the column alone" do
    {
      {T.time32(Unit::Second), "2024-01-15"}, {T.time32(Unit::Second), "25:00:00"}, {T.time64, "01:02:03Z"},
      {T.time64, "01:60"}, {T.time64, ""}, {T.date64, "01:02"}, {T.decimal32(9, 2), "1,5"}, {T.decimal32(9, 2), "."},
      {T.decimal32(9, 2), "1.2.3"}, {T.decimal32(9, 2), "1e"}, {T.decimal32(9, 2), "--1"}, {T.decimal32(9, 2), ""},
      {T.int64, "5"}, {T.float16, "5"}, {T.boolean, "true"}, {T.fixed_size_binary(2), "ab"},
    }.each do |type, text|
      predicate = P.eq("x", text)
      normalize(predicate, type).should be(predicate)
    end
    P.parse_partition_value("23:59:60", T.time64).should be_nil
  end

  it "keeps the meaning of times between two values" do
    type = T.time32(Unit::Second)
    normalize(P.lt("x", "00:00:05.5"), type).should eq(P.lte("x", 5_i32))
    normalize(P.gte("x", "00:00:05.5"), type).should eq(P.gt("x", 5_i32))
    normalize(P.gte("x", "00:00:05.000"), type).should eq(P.gte("x", 5_i32))
    normalize(P.lt("x", "1970-01-01 00:00:00.0005"), T.date64).should eq(P.lte("x", 0_i64))
    equal = P.eq("x", "00:00:05.5")
    normalize(equal, type).should be(equal)
  end

  it "converts text and integers to unscaled decimals of any width" do
    decimals(2).each do |type|
      {
        "12.34" => 1_234, "-12.3" => -1_230, "5" => 500, "+0.010" => 1, ".5" => 50, "5." => 500,
        "1.5e1" => 1_500, "12300E-3" => 1_230, " 7 " => 700, "0e99999" => 0,
      }.each do |text, unscaled|
        value = normalize(P.eq("x", text), type).value
        {type, text, value}.should eq({type, text, unscaled})
        value.should be_a(Int128)
      end
      [5_i8, 5_u8, 5, 5_i64, 5_u64].each { |five| normalize(P.eq("x", five), type).value.should eq(500_i128) }
      unscaled = P.eq("x", 5_i128)
      normalize(unscaled, type).should be(unscaled)
      float = P.eq("x", 5.0)
      normalize(float, type).should be(float)
      normalize(P.in_list("x", [1, "2.5", nil, 3_i128, "0.001"] of Arrow::PredicateValue), type).values
        .should eq([100_i128, 250_i128, nil, 3_i128, "0.001"] of Arrow::PredicateValue)
    end
  end

  it "keeps the meaning of numbers between two decimals" do
    decimals(1).each do |type|
      normalize(P.lt("x", "0.25"), type).should eq(P.lte("x", 2_i128))
      normalize(P.gt("x", "0.25"), type).should eq(P.gt("x", 2_i128))
      normalize(P.lte("x", "-0.25"), type).should eq(P.lte("x", -3_i128))
      normalize(P.gte("x", "-1e-9"), type).should eq(P.gt("x", -1_i128))
      normalize(P.neq("x", "0.25"), type).value.should eq("0.25")
    end
    hundreds = T.decimal32(5, -2)
    normalize(P.eq("x", 1200), hundreds).value.should eq(12_i128)
    normalize(P.gte("x", 1250), hundreds).should eq(P.gt("x", 12_i128))
    normalize(P.lt("x", -1250), hundreds).should eq(P.lte("x", -13_i128))
  end

  it "keeps numbers beyond the column's range beyond it" do
    normalize(P.lt("x", 1_000_000), T.decimal32(5, 2)).value.should eq(100_000_000_i128)
    {T.decimal128(38, 38), T.decimal64(18, 38)}.each do |type|
      normalize(P.lt("x", Int64::MAX), type).value.should eq(Int128::MAX)
      normalize(P.lt("x", "-1e60"), type).value.should eq(Int128::MIN)
      normalize(P.lt("x", "9" * 1_000), type).value.should eq(Int128::MAX)
    end
    wide = P.lt("x", "1e60")
    normalize(wide, T.decimal256(76, 0)).should be(wide)
  end

  it "keeps the meaning of points in time that nanoseconds do not reach" do
    type = T.timestamp(Unit::Nanosecond)
    rows = [Int64::MIN, Int64::MIN + 1, -1_i64, 0_i64, Int64::MAX - 1, Int64::MAX]
    holds = ->(predicate : P, row : Int64) do
      order = P.compare_values(row, predicate.value).not_nil!
      {P.lt("x", 0).op => order < 0, P.lte("x", 0).op => order <= 0, P.gt("x", 0).op => order > 0, P.gte("x", 0).op => order >= 0}[predicate.op]
    end
    {"9999-12-31" => true, "2262-04-12" => true, "1677-09-21" => false, "0001-01-01T00:00:00Z" => false}.each do |text, after|
      {P.lt("x", text) => after, P.lte("x", text) => after, P.gt("x", text) => !after, P.gte("x", text) => !after}.each do |predicate, expected|
        converted = normalize(predicate, type)
        {predicate, rows.map { |row| holds.call(converted, row) }}.should eq({predicate, rows.map { expected }})
      end
      P.parse_partition_value(text, type).should be_nil
      equal = P.eq("x", text)
      normalize(equal, type).should be(equal)
    end
    normalize(P.lt("x", "9999-12-31"), T.timestamp(Unit::Microsecond)).should eq(P.lt("x", 253_402_214_400_000_000_i64))
  end

  it "reads decimal partition values with an exponent, as Java writes them" do
    decimals(8).each do |type|
      P.parse_partition_value("0E-10", type).should eq(0_i128)
      P.parse_partition_value("-1.5E-7", type).should eq(-15_i128)
      P.parse_partition_value("1E-9", type).should be_nil
    end
    P.parse_partition_value("1.2E+3", T.decimal128(10, -2)).should eq(12_i128)
    P.parse_partition_value("1E+7", T.decimal32(9, 2)).should be_nil
    P.parse_partition_value("1E+99", T.decimal256(76, 0)).should be_nil
  end

  it "gives equal predicates equal hashes" do
    a = P.eq("x", 1).and(P.in_list("y", ["a", nil] of Arrow::PredicateValue)).not
    b = P.eq("x", 1_i64).and(P.in_list("y", ["a", nil] of Arrow::PredicateValue)).not
    a.should eq(b)
    Set{a, b, P.eq("x", 2)}.size.should eq(2)
  end

  it "reads partition values of every scalar type" do
    P.parse_partition_value("1.5", T.float16).should eq(1.5_f32)
    P.parse_partition_value("ab", T.fixed_size_binary(2)).should eq("ab".to_slice)
    P.parse_partition_value("abc", T.fixed_size_binary(2)).should be_nil
    decimals(2).each { |type| P.parse_partition_value("-1.25", type).should eq(-125_i128) }
    P.parse_partition_value("1234567.89", T.decimal32(9, 2)).should eq(123_456_789_i128)
    P.parse_partition_value("12345678.90", T.decimal32(9, 2)).should be_nil
    P.parse_partition_value("9" * 38, T.decimal256(76, 0)).should eq(10_i128 ** 38 - 1)
    P.parse_partition_value("9" * 39, T.decimal256(76, 0)).should be_nil
    P.parse_partition_value("a", T.dictionary(value_type: T.utf8_view)).should eq("a")
    P.parse_partition_value("a", T.list(T.utf8_view)).should be_nil
  end

  it "rounds partition values of half precision as IEEE 754 does" do
    {
      "0.1" => 0.0999755859375_f32, "65504" => 65504_f32, "65519.9" => 65504_f32, "65520" => Float32::INFINITY,
      "-1e9" => -Float32::INFINITY, "6e-8" => 5.9604645e-8_f32, "2e-8" => 0_f32, "1.00048828125" => 1_f32,
      "1.0014648437500001" => 1.001953125_f32, "inf" => Float32::INFINITY,
    }.each do |text, value|
      {text, P.parse_partition_value(text, T.float16)}.should eq({text, value})
    end
    P.parse_partition_value("nan", T.float16).as(Float32).nan?.should be_true
  end
end
