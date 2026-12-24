# arrow-predicate

Canonical pushdown predicate AST (`Arrow::Predicate`, `Arrow::PredicateOp`, `Arrow::PredicateValue`), exact cross-type scalar comparison, schema-aware temporal normalization, and partition value parsing for Crystal Arrow file formats and table engines.

## Features

- **Canonical Pushdown AST (`Arrow::Predicate`, `Arrow::Predicate::Kind`, `Arrow::PredicateOp`):** Composable predicate trees supporting `eq`, `neq`, `lt`, `lte`, `gt`, `gte`, `in_list`, `not_in_list`, `is_null`, `is_not_null`, `and`, `or`, `not`, and `always_false`, plus `PredicateOp#negate` and `PredicateOp#flip`.
- **Column Discovery (`Predicate#referenced_columns`, `Predicate.collect_columns`, `Predicate#collect_columns`):** Collects all referenced column names across single predicates or predicate lists for projection pushdown and stats lookup.
- **Schema-Aware Temporal Normalization (`Predicate.normalize_for_schema`, `Predicate#normalize_for_schema`):** Coerces ISO-8601 date/timestamp string literals targeting `Date32` or `Timestamp` columns into canonical `Int32`/`Int64` values with a zero-allocation fast path when unchanged.
- **Exact Cross-Type Scalar Comparison (`Predicate.compare_values`):** Lossless comparison across all signed/unsigned/128-bit integers, IEEE-754 floats, booleans, strings, and raw `Bytes` (handling `Int64::MAX` vs `2^63.0`, `(1 << 53) + 1`, `-0.0 == 0.0`, and `NaN` safely).
- **Partition Value Parsing (`Predicate.parse_partition_value`):** Parses string-encoded Delta, Iceberg, or DuckLake partition values into typed `PredicateValue`s matching any `Arrow::DataType`.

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
  Arrow::Field.new("amount", Arrow::DataType.float64, nullable: true),
])

raw_preds = [
  Arrow::Predicate.gte("event_date", "2026-01-01"),
  Arrow::Predicate.in_list("region", ["us-east", "eu-west"]).and(
    Arrow::Predicate.is_not_null("amount")
  ),
]

# Normalize ISO-8601 date/timestamp literals to Date32 Int32 / Timestamp Int64
preds = Arrow::Predicate.normalize_for_schema(raw_preds, schema)
puts Arrow::Predicate.collect_columns(preds) # => Set{"event_date", "region", "amount"}
puts preds[0]                                # => event_date >= 20454
```

## Testing

```bash
crystal tool format --check src spec
crystal spec
crystal spec -Dexecution_context
```

## License

MIT
