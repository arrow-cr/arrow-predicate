# arrow-predicate

Canonical pushdown predicate AST (`Arrow::Predicate`, `Arrow::PredicateOp`, `Arrow::PredicateValue`), exact cross-type scalar comparison, schema-aware literal conversion, and partition value parsing for Crystal Arrow file formats and table engines.

## Features

- **Canonical Pushdown AST (`Arrow::Predicate`, `Arrow::Predicate::Kind`, `Arrow::PredicateOp`):** Composable predicate trees supporting `eq`, `neq`, `lt`, `lte`, `gt`, `gte`, `in_list`, `not_in_list`, `is_null`, `is_not_null`, `and`, `or`, `not`, and `always_false`, plus `PredicateOp#negate` and `PredicateOp#flip`.
- **Column Discovery (`Predicate#referenced_columns`, `Predicate.collect_columns`, `Predicate#collect_columns`):** Collects all referenced column names across single predicates or predicate lists for projection pushdown and stats lookup.
- **Schema-Aware Literals (`Predicate.normalize_for_schema`, `Predicate#normalize_for_schema`):** Converts literals to the form in which a column holds its values: date, time and timestamp text to the unit of a `Date32`, `Date64`, `Time32`, `Time64` or `Timestamp` column, and text and integers to the unscaled `Int128` of a `Decimal32`, `Decimal64`, `Decimal128` or `Decimal256` column. An `Int128` literal is taken as unscaled already, an integer for a temporal column as its unit, and floats stay floats. Dictionary and run-end encoded columns count as what they encode. A literal finer than the column's unit (a day, a tick, or the last decimal) keeps its meaning: `<` and `>=` are rewritten to the value below, while `=`, `!=` and `IN` keep the literal. So does one beyond the range of the column, such as `9999-12-31` in nanoseconds. Nothing is allocated when nothing changes.
- **Fields of structs (`Predicate::ColumnPath`):** A predicate on `"address.city"` means the field `city` of the struct `address`, unless a column has that very name. `ColumnPath.find?` resolves such names, and gives nothing if they are ambiguous or lead through lists or maps.
- **Exact Cross-Type Scalar Comparison (`Predicate.compare_values`):** Lossless comparison across all signed/unsigned/128-bit integers, IEEE-754 floats, booleans, strings, and raw `Bytes` (handling `Int64::MAX` vs `2^63.0`, `(1 << 53) + 1`, `-0.0 == 0.0`, and `NaN` safely).
- **Partition Value Parsing (`Predicate.parse_partition_value`):** Parses string-encoded Delta, Iceberg, or DuckLake partition values into typed `PredicateValue`s matching any scalar `Arrow::DataType`: `Float16` as `Float32`, and decimals of any width, with or without an exponent, as unscaled `Int128` (`nil` for a `Decimal256` beyond that). Dates and timestamps are read as `YYYY-MM-DD[(T| )HH[:MM[:SS[.fraction]]]][zone]` or in the other forms of ISO 8601, without raising; text that is not one as a whole, such as `0044-03-15 (BC)`, gives `nil`.

## Installation

Add this to your application's `shard.yml`:

```yaml
dependencies:
  arrow-predicate:
    github: arrow-cr/arrow-predicate
    version: ~> 1.0.0
```

## Quick Example

```crystal
require "arrow-predicate"

schema = Arrow::Schema.new([
  Arrow::Field.new("event_date", Arrow::DataType.date32, nullable: false),
  Arrow::Field.new("region", Arrow::DataType.utf8_view, nullable: false),
  Arrow::Field.new("amount", Arrow::DataType.decimal64(12, 2), nullable: true),
])

raw_preds = [
  Arrow::Predicate.gte("event_date", "2026-01-01"),
  Arrow::Predicate.in_list("region", ["us-east", "eu-west"]).and(
    Arrow::Predicate.gt("amount", 100)
  ),
]

# Dates become days since 1970, and numbers unscaled decimals.
preds = Arrow::Predicate.normalize_for_schema(raw_preds, schema)
puts Arrow::Predicate.collect_columns(preds) # => Set{"event_date", "region", "amount"}
puts preds[0]                                # => event_date >= 20454
puts preds[1].right                          # => amount > 10000
```

## Testing

```bash
crystal tool format --check src spec
crystal spec
crystal spec -Dexecution_context
crystal spec --release -Darrow_gc_stress # finds buffers used after they were garbage-collected
```

## License

MIT
