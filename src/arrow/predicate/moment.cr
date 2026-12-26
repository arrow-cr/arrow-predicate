module Arrow
  class Predicate
    # A date or timestamp read from text.
    #
    # Read are `YYYY-MM-DD`, alone or followed by `T` or spaces and `HH[:MM[:SS[.fraction]]]`,
    # that with `Z`, `UTC`, `+HH`, `+HHMM` or `+HH:MM[:SS]` if it has a zone, and the compact, week
    # and ordinal forms of ISO 8601. Text that goes on after that is not a moment: what
    # follows may change the meaning, as in `0044-03-15 (BC)`.
    #
    # Parsing never raises, for it runs once per file and column of a scan.
    # :nodoc:
    struct Moment
      private SECONDS_PER_DAY = 86_400_i64

      # The forms left to `Time`, which ignores what follows the part it understands.
      private OTHER_ISO_8601 = /\A\d{4}-?(?:W\d\d-?[1-7]|\d{3}|\d\d-?\d\d)(T\d\d(?::?\d\d(?::?\d\d)?)?(?:[.,]\d+)?(Z|[+-]\d\d(?::?\d\d)?)?)?\z/

      # Seconds between 1970-01-01 00:00:00 and the date and time as written.
      getter local_seconds : Int64
      getter nanoseconds : Int64
      # Seconds that the zone is ahead of UTC.
      getter utc_offset : Int32
      # Whether the text has digits beyond the nanosecond that are not zero.
      getter? finer : Bool

      def initialize(@local_seconds, @nanoseconds = 0_i64, @utc_offset = 0, @finer = false)
      end

      def utc_seconds : Int64
        @local_seconds - @utc_offset
      end

      # The day as written: a time zone does not move it.
      def days : Int32
        (@local_seconds // SECONDS_PER_DAY).to_i32
      end

      # The date and time as written in units of `unit`, rounded down.
      def local_ticks?(unit : Arrow::TimeUnit) : Int64?
        ticks?(@local_seconds, unit)
      end

      # The point in time in units of `unit`, rounded down.
      def utc_ticks?(unit : Arrow::TimeUnit) : Int64?
        ticks?(utc_seconds, unit)
      end

      private def ticks?(seconds : Int64, unit : Arrow::TimeUnit) : Int64?
        case unit
        in .second?      then seconds
        in .millisecond? then seconds * 1_000 + @nanoseconds // 1_000_000
        in .microsecond? then seconds * 1_000_000 + @nanoseconds // 1_000
        in .nanosecond?  then seconds * 1_000_000_000 + @nanoseconds
        end
      rescue OverflowError
        nil
      end

      def whole_days? : Bool
        !@finer && @nanoseconds == 0 && @local_seconds % SECONDS_PER_DAY == 0
      end

      # Whether this is a whole number of units of `unit`.
      def whole_ticks?(unit : Arrow::TimeUnit) : Bool
        return false if @finer
        case unit
        in .second?      then @nanoseconds == 0
        in .millisecond? then @nanoseconds % 1_000_000 == 0
        in .microsecond? then @nanoseconds % 1_000 == 0
        in .nanosecond?  then true
        end
      end

      # Reads the time of a day, `HH:MM[:SS[.fraction]]`.
      def self.parse_time?(text : String) : self?
        Parser.new(text.to_slice).parse_time?
      end

      def self.parse?(text : String) : self?
        bytes = text.to_slice
        first = bytes[0]? || return nil
        return nil unless digit?(first)
        Parser.new(bytes).parse? || parse_other?(text)
      end

      private def self.parse_other?(text : String) : self?
        match = OTHER_ISO_8601.match(text) || return nil
        text += "T00" unless match[1]?
        text += 'Z' unless match[2]?
        time = Time.parse_iso8601(text)
        # `Time` carries on counting after the last week of the year.
        return nil if text.includes?('W') && time.calendar_week[0] != text[0, 4].to_i
        new(time.to_unix + time.offset, time.nanosecond.to_i64, time.offset)
      rescue Time::Format::Error | Time::Location::InvalidTimezoneOffsetError | ArgumentError
        nil
      end

      protected def self.digit?(byte : UInt8) : Bool
        48_u8 <= byte <= 57_u8
      end

      # The days from the Unix epoch to a date that exists.
      protected def self.days_from_epoch(year : Int32, month : Int32, day : Int32) : Int64
        # Counts from March, so that leap days come last, in eras of 400 years.
        year -= 1 if month <= 2
        era = year // 400
        year_of_era = year - era * 400
        day_of_year = (153 * ((month + 9) % 12) + 2) // 5 + day - 1
        day_of_era = year_of_era * 365 + year_of_era // 4 - year_of_era // 100 + day_of_year
        era.to_i64 * 146_097 + day_of_era - 719_468
      end

      private struct Parser
        def initialize(@bytes : Bytes)
          @pos = 0
          @has_seconds = false
        end

        def parse? : Moment?
          year = number?(4, 9999) || return nil
          return nil unless skip?('-')
          month = number?(2, 12) || return nil
          return nil unless skip?('-')
          day = number?(2, 31) || return nil
          return nil if year == 0 || month == 0 || day == 0 || day > Time.days_in_month(year, month)
          seconds = Moment.days_from_epoch(year, month, day) * SECONDS_PER_DAY

          separated = skip?('T') || skip?('t') || skip_spaces?
          return Moment.new(seconds) if at_end?
          return nil unless separated

          seconds += time_of_day? || return nil
          nanoseconds, finer = fraction? || return nil
          offset = zone? || return nil
          skip_spaces?
          Moment.new(seconds, nanoseconds, offset, finer) if at_end?
        end

        def parse_time? : Moment?
          return nil unless @bytes.includes?(':'.ord.to_u8)
          seconds = time_of_day? || return nil
          nanoseconds, finer = fraction? || return nil
          Moment.new(seconds.to_i64, nanoseconds, 0, finer) if at_end?
        end

        private def time_of_day? : Int32?
          seconds = (number?(2, 23) || return nil) * 3600
          return seconds unless skip?(':')
          seconds += (number?(2, 59) || return nil) * 60
          return seconds unless skip?(':')
          seconds += number?(2, 59) || return nil
          @has_seconds = true
          seconds
        end

        # The decimals of a second in nanoseconds, and whether more follow.
        private def fraction? : {Int64, Bool}?
          # Decimals of an hour or a minute are left to `Time`.
          return {0_i64, false} unless @has_seconds && (skip?('.') || skip?(','))
          start = @pos
          value = 0_i64
          finer = false
          while (byte = @bytes[@pos]?) && Moment.digit?(byte)
            if @pos - start < 9
              value = value * 10 + (byte - 48)
            elsif byte != 48
              finer = true
            end
            @pos += 1
          end
          digits = @pos - start
          return nil if digits == 0
          {digits < 9 ? value * 10_i64 ** (9 - digits) : value, finer}
        end

        # The seconds that a zone, if there is one, is ahead of UTC.
        private def zone? : Int32?
          skip_spaces?
          return 0 if at_end? || skip?('Z') || skip?('z')
          return 0 if skip?('U') && skip?('T') && skip?('C')
          sign = skip?('+') ? 1 : (skip?('-') ? -1 : return nil)
          hours = two_digits?(23) || return nil
          minutes = 0
          if skip?(':') || @bytes[@pos]?.try { |byte| Moment.digit?(byte) }
            minutes = two_digits?(59) || return nil
          end
          # Local mean times of old dates are ahead by odd seconds.
          seconds = skip?(':') ? (two_digits?(59) || return nil) : 0
          sign * (hours * 3600 + minutes * 60 + seconds)
        end

        private def at_end? : Bool
          @pos == @bytes.size
        end

        private def skip?(char : Char) : Bool
          return false unless @bytes[@pos]? == char.ord
          @pos += 1
          true
        end

        private def skip_spaces? : Bool
          start = @pos
          while @bytes[@pos]? == 32
            @pos += 1
          end
          @pos > start
        end

        private def two_digits?(limit : Int32) : Int32?
          start = @pos
          value = number?(2, limit)
          value if @pos - start == 2
        end

        # Reads at least one and at most `digits` digits of a number up to `limit`.
        private def number?(digits : Int32, limit : Int32) : Int32?
          start = @pos
          value = 0
          while @pos - start < digits && (byte = @bytes[@pos]?) && Moment.digit?(byte)
            value = value * 10 + (byte - 48)
            @pos += 1
          end
          value if @pos > start && value <= limit
        end
      end
    end
  end
end
