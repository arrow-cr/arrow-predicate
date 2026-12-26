module Arrow
  class Predicate
    # What a column name in a predicate stands for: a column of a schema, or a field of
    # structs in one, with the names of all of them joined by dots.
    #
    # ```
    # schema = Arrow::Schema.new([
    #   Arrow::Field.new("place", Arrow::DataType.struct_type([Arrow::Field.new("city", Arrow::DataType.utf8_view)])),
    # ])
    # found = Arrow::Predicate::ColumnPath.find?("place.city", schema).not_nil!
    # found.names     # => ["place", "city"]
    # found.data_type # => Utf8View
    # ```
    struct ColumnPath
      # The names of the column and the fields below it.
      getter names : Array(String)
      # Type of the values.
      getter data_type : Arrow::DataType
      # Whether the value may be null, also because a struct that it is in is.
      getter? nullable : Bool

      def initialize(@names : Array(String), @data_type : Arrow::DataType, @nullable : Bool)
      end

      # Returns what `name` stands for in `schema`, or `nil` if that is nothing or not clear.
      # A column of that very name comes before a field of a struct. Fields within lists and
      # maps have no single value per row, and are not found.
      def self.find?(name : String, schema : Arrow::Schema) : ColumnPath?
        if index = schema.index_of?(name)
          field = schema[index]
          return new([name], field.data_type, field.nullable?)
        end
        return nil unless name.includes?('.')
        found = [] of Array(Arrow::Field)
        search(name, schema.fields, [] of Arrow::Field, found)
        return nil unless found.size == 1
        fields = found[0]
        new(fields.map(&.name), fields[-1].data_type, fields.any?(&.nullable?))
      end

      # Returns the type of what `name` stands for in `schema`, see `.find?`.
      def self.data_type?(name : String, schema : Arrow::Schema) : Arrow::DataType?
        if index = schema.index_of?(name)
          return schema[index].data_type
        end
        find?(name, schema).try(&.data_type) if name.includes?('.')
      end

      # Adds the fields on each way to `name`, until there are two of them. Names may
      # contain dots themselves.
      private def self.search(name : String, fields : Array(Arrow::Field), above : Array(Arrow::Field), found : Array(Array(Arrow::Field))) : Nil
        fields.each do |field|
          return if found.size > 1
          if field.name == name
            found << (above + [field])
          elsif field.data_type.struct? && name.starts_with?(field.name) && name.byte_at?(field.name.bytesize) == '.'.ord
            children = field.data_type.child_fields || next
            search(name.byte_slice(field.name.bytesize + 1), children, above + [field], found)
          end
        end
      end
    end
  end
end
