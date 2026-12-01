require "test_helper"
require "bigdecimal"

class PreparedStatementTest < TrilogyTest
  def setup
    @client = new_tcp_client
    create_test_table(@client)
    super
  end

  def teardown
    ensure_closed @client
    super
  end

  def test_prepare_returns_statement
    stmt = @client.prepare("SELECT ?, ?")

    assert_kind_of Trilogy::Statement, stmt
    assert_kind_of Integer, stmt.id
    assert_equal 2, stmt.param_count
    assert_equal 2, stmt.column_count
    assert_equal 0, stmt.warning_count
    assert_same @client, stmt.connection
    refute_predicate stmt, :closed?
  end

  def test_statement_cannot_be_instantiated_directly
    assert_raises(NoMethodError, TypeError) { Trilogy::Statement.new }
  end

  def test_execute_returns_result
    stmt = @client.prepare("SELECT ? AS a, ? AS b")
    result = stmt.execute(1, "two")

    assert_kind_of Trilogy::Result, result
    assert_equal ["a", "b"], result.fields
    assert_equal [[1, "two"]], result.rows
    assert_kind_of Float, result.query_time
    assert_nil result.affected_rows
  end

  def test_field_names_are_frozen_and_use_the_connection_encoding
    sql = "SELECT 1 AS `café`"
    [@client.query(sql), @client.prepare(sql).execute].each do |result|
      assert_equal ["café"], result.fields
      assert_equal @client.encoding, result.fields.first.encoding
      assert_predicate result.fields.first, :frozen?
    end
  end

  def test_cast_error_shuts_down_the_connection
    stmt = @client.prepare("SELECT CAST('2020-00-01' AS DATE)")

    assert_raises(Trilogy::CastError) { stmt.execute }
    assert_raises_connection_error { @client.ping }
  end

  def test_execute_read_timeout_shuts_down_the_connection
    stmt = @client.prepare("SELECT SLEEP(?)")
    @client.read_timeout = 0.05

    assert_raises(Trilogy::TimeoutError) { stmt.execute(1) }
    assert_raises_connection_error { @client.ping }
  end

  def test_execute_many_times
    stmt = @client.prepare("SELECT ? + 1")

    assert_equal [[2]], stmt.execute(1).rows
    assert_equal [[3]], stmt.execute(2).rows
    assert_equal [[-9]], stmt.execute(-10).rows
  end

  def test_execute_without_params
    stmt = @client.prepare("SELECT 1, 'a'")

    assert_equal 0, stmt.param_count
    assert_equal [[1, "a"]], stmt.execute.rows
  end

  def test_execute_with_wrong_number_of_params
    stmt = @client.prepare("SELECT ?, ?")

    err = assert_raises(ArgumentError) { stmt.execute(1) }
    assert_includes err.message, "given 1, expected 2"

    # The connection is still usable
    assert_equal [[1, 2]], stmt.execute(1, 2).rows
  end

  def test_prepare_syntax_error
    err = assert_raises(Trilogy::QueryError) { @client.prepare("SELEKT ?") }
    assert_equal 1064, err.error_code

    assert_equal [[1]], @client.query("SELECT 1").rows
  end

  def test_execute_error_keeps_connection_usable
    stmt = @client.prepare("INSERT INTO trilogy_test (id) VALUES (?)")
    stmt.execute(1)

    err = assert_raises(Trilogy::ProtocolError) { stmt.execute(1) }
    assert_equal 1062, err.error_code

    stmt.execute(2)
    assert_equal [[2]], @client.query("SELECT COUNT(*) FROM trilogy_test").rows
  end

  def test_insert_update_delete
    insert = @client.prepare("INSERT INTO trilogy_test (int_test) VALUES (?)")

    result = insert.execute(10)
    assert_equal 1, result.affected_rows
    assert_equal 1, result.last_insert_id
    assert_equal 1, insert.affected_rows
    assert_equal 1, insert.last_insert_id
    assert_equal [], result.rows

    insert.execute(20)
    assert_equal 2, insert.last_insert_id

    update = @client.prepare("UPDATE trilogy_test SET int_test = int_test + ? WHERE int_test >= ?")
    result = update.execute(1, 10)
    assert_equal 2, result.affected_rows
    assert_equal 2, update.affected_rows

    delete = @client.prepare("DELETE FROM trilogy_test WHERE int_test = ?")
    assert_equal 1, delete.execute(11).affected_rows

    assert_equal [[21]], @client.query("SELECT int_test FROM trilogy_test").rows
  end

  def test_warning_count
    stmt = @client.prepare("SELECT 1 + ?")
    stmt.execute("1x")

    assert_equal 1, stmt.warning_count
  end

  def test_bind_types
    stmt = @client.prepare("SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?")
    row = stmt.execute(nil, true, false, 42, -42, 1.5, "str", BigDecimal("12.34"), 2**63 - 1).rows.first

    assert_equal [nil, 1, 0, 42, -42, 1.5, "str", BigDecimal("12.34"), 2**63 - 1], row
  end

  def test_temporal_binds_are_converted_to_database_timezone
    previous_tz = ENV["TZ"]
    ENV["TZ"] = "America/Los_Angeles"
    stmt = @client.prepare("SELECT ?")
    [Trilogy::QUERY_FLAGS_DEFAULT,
      Trilogy::QUERY_FLAGS_DEFAULT | Trilogy::QUERY_FLAGS_LOCAL_TIMEZONE].each do |flags|
      @client.query_flags = flags
      [Time.new(2024, 1, 15, 10, 0, Rational(123456, 1000000), "-05:00"),
        DateTime.new(2024, 1, 15, 10, 0, Rational(123456, 1000000), "-05:00")].each do |value|
        result = stmt.execute(value).rows.first.first
        assert_equal value.to_time.to_r, result.to_r
        assert_equal flags & Trilogy::QUERY_FLAGS_LOCAL_TIMEZONE == 0 ? 0 : -8 * 3600, result.utc_offset
      end
    end
  ensure
    ENV["TZ"] = previous_tz
  end

  def test_binds_array_can_shrink_during_conversion
    stmt = @client.prepare("SELECT " + (["?"] * 600).join(","))
    binds = Array.new(600) { |i| "v#{i}" }
    shrinking = Object.new
    shrinking.define_singleton_method(:to_str) do
      binds.clear
      GC.start
      5000.times { [1, 2, 3, "x" * 40] }
      "shrunk"
    end
    binds[0] = shrinking
    begin
      @client.send(:_stmt_execute, stmt, binds)
    rescue StandardError
      # A normal Ruby exception is fine; reading freed array slots is not.
    end
    assert true
  end

  def test_close_after_read_timeout
    client = new_tcp_client(read_timeout: 0.05)
    stmt = client.prepare("SELECT SLEEP(1)")
    assert_raises(Trilogy::TimeoutError) { stmt.execute }
    assert_nil stmt.close
    assert_predicate stmt, :closed?
  ensure
    client&.close
  end

  def test_ensure_close_does_not_mask_read_timeout
    client = new_tcp_client(read_timeout: 0.05)
    stmt = client.prepare("SELECT SLEEP(1)")
    assert_raises(Trilogy::TimeoutError) do
      begin
        stmt.execute
      ensure
        stmt.close
      end
    end
    assert_predicate stmt, :closed?
  ensure
    client&.close
  end

  def test_invalid_binary_microseconds
    # Relay a real handshake and metadata, replacing only the single binary
    # result row. This exercises the Ruby caster with server-supplied bad data.
    %w[DATETIME TIMESTAMP TIME].each do |type|
      [Trilogy::QUERY_FLAGS_DEFAULT, Trilogy::QUERY_FLAGS_NONE].each do |flags|
        with_binary_row(type, 1_000_000) do |client, stmt|
          client.query_flags = flags
          assert_raises(Trilogy::CastError) { stmt.execute }
        end
      end
    end
  end

  def test_pending_statement_closes_is_private
    refute_respond_to @client, :pending_statement_closes
    assert_equal 0, @client.send(:pending_statement_closes)
  end

  def test_bind_unsigned_bigint
    @client.query("INSERT INTO trilogy_test (unsigned_big_int_test) VALUES (0)")
    stmt = @client.prepare("UPDATE trilogy_test SET unsigned_big_int_test = ?")
    stmt.execute(2**64 - 1)

    assert_equal [[2**64 - 1]], @client.query("SELECT unsigned_big_int_test FROM trilogy_test").rows
  end

  def test_bind_integers_at_and_past_the_64_bit_boundaries
    stmt = @client.prepare("SELECT ?")

    assert_equal [[2**64 - 1]], stmt.execute(2**64 - 1).rows
    assert_equal [[-(2**63)]], stmt.execute(-(2**63)).rows

    # Past the boundaries the value is sent as a DECIMAL, and reads back as an
    # equal BigDecimal.
    [2**64, -(2**63) - 1, 10**80, -(10**80)].each do |value|
      result = stmt.execute(value).rows.first.first
      assert_kind_of BigDecimal, result
      assert_equal value, result
    end
  end

  def test_out_of_range_integer_binds_compare_like_the_text_protocol
    @client.query("CREATE TEMPORARY TABLE unsigned_ids (id BIGINT UNSIGNED PRIMARY KEY)")
    @client.query("INSERT INTO unsigned_ids VALUES (1), (#{2**64 - 1})")
    @client.query("CREATE TEMPORARY TABLE signed_ids (id BIGINT PRIMARY KEY)")
    @client.query("INSERT INTO signed_ids VALUES (1), (#{-(2**63)})")

    in_list = "SELECT id FROM unsigned_ids WHERE id IN (%s, %s) ORDER BY id"
    [[1, 2**64], [2**64 - 1, 2**64], [2**64, 2**64 + 1], [1, 10**80]].each do |a, b|
      expected = @client.query(format(in_list, a, b)).rows
      assert_equal expected, @client.prepare(format(in_list, "?", "?")).execute(a, b).rows, "IN (#{a}, #{b})"
    end
    assert_equal [[1]], @client.prepare(format(in_list, "?", "?")).execute(1, 2**64).rows

    equal = "SELECT id FROM signed_ids WHERE id = %s"
    [-(2**63), -(2**63) - 1, -(10**80)].each do |value|
      expected = @client.query(format(equal, value)).rows
      assert_equal expected, @client.prepare(format(equal, "?")).execute(value).rows, "id = #{value}"
    end
    assert_equal [], @client.prepare(format(equal, "?")).execute(-(2**63) - 1).rows
  end

  def test_out_of_range_integer_insert_is_rejected_by_the_server_in_strict_mode
    @client.query("SET SESSION sql_mode = 'STRICT_ALL_TABLES'")
    @client.query("CREATE TEMPORARY TABLE strict_ids (id BIGINT UNSIGNED)")
    insert = @client.prepare("INSERT INTO strict_ids VALUES (?)")

    text_error = assert_raises(Trilogy::ProtocolError) { @client.query("INSERT INTO strict_ids VALUES (#{2**64})") }
    bind_error = assert_raises(Trilogy::ProtocolError) { insert.execute(2**64) }
    assert_equal text_error.error_code, bind_error.error_code
    assert_equal 0, @client.query("SELECT COUNT(*) FROM strict_ids").rows.first.first
  end

  def test_bind_time_date_and_datetime
    stmt = @client.prepare(<<-SQL)
      INSERT INTO trilogy_test (date_time_with_precision_test, date_test, date_time_test) VALUES (?, ?, ?)
    SQL
    stmt.execute(Time.utc(2020, 2, 3, 4, 5, 6, 789012), Date.new(1980, 8, 27), DateTime.new(2001, 2, 3, 4, 5, 6))

    row = @client.query("SELECT date_time_with_precision_test, date_test, date_time_test FROM trilogy_test").rows.first
    assert_equal [Time.utc(2020, 2, 3, 4, 5, 6, 789012), Date.new(1980, 8, 27), Time.utc(2001, 2, 3, 4, 5, 6)], row
  end

  def test_rejects_out_of_range_temporal_years_before_execute
    stmt = @client.prepare("INSERT INTO trilogy_test (date_test) VALUES (?)")
    [-1, 10_000, 67_561].each do |year|
      [Time.utc(year, 1, 1), DateTime.new(year, 1, 1), Date.new(year, 1, 1)].each do |value|
        assert_raises(RangeError) { stmt.execute(value) }
      end
    end
    assert_equal [[0]], @client.query("SELECT COUNT(*) FROM trilogy_test").rows
    assert_equal 1, stmt.execute(Date.new(9999, 12, 31)).affected_rows
  end

  def test_decimal_bind_validates_and_snapshots_to_s
    formatted = nil
    decimal = BigDecimal("12.34")
    # BigDecimal instances are frozen, and newer versions do not preserve a
    # subclass through _load. Override #to_s for this instance only.
    original_to_s = BigDecimal.instance_method(:to_s)
    BigDecimal.define_method(:to_s) do |*args|
      equal?(decimal) ? formatted : original_to_s.bind(self).call(*args)
    end
    stmt = @client.prepare("SELECT ?, ?")
    assert_raises(TypeError) { stmt.execute(decimal, "x") }

    formatted = +"12.34"
    later_bind = Object.new
    later_bind.define_singleton_method(:to_str) { formatted.replace("99.99"); "x" }
    assert_equal [[BigDecimal("12.34"), "x"]], stmt.execute(decimal, later_bind).rows
  ensure
    BigDecimal.define_method(:to_s, original_to_s) if original_to_s
  end

  def test_bind_unsupported_type
    stmt = @client.prepare("SELECT ?")

    err = assert_raises(TypeError) { stmt.execute(Object.new) }
    assert_includes err.message, "Object"
  end

  def test_bind_object_with_to_str
    stmt = @client.prepare("SELECT ?")
    obj = Object.new
    def obj.to_str = "converted"

    assert_equal [["converted"]], stmt.execute(obj).rows
  end

  def test_bind_string_is_converted_to_connection_encoding
    stmt = @client.prepare("SELECT ?")

    assert_equal [["café"]], stmt.execute("café".encode(Encoding::ISO_8859_1)).rows
  end

  def test_bind_binary_string
    stmt = @client.prepare("INSERT INTO trilogy_test (blob_test) VALUES (?)")
    data = "\x00\xFF\x01binary".b
    stmt.execute(data)

    assert_equal [[data]], @client.query("SELECT blob_test FROM trilogy_test").rows
  end

  # Bound strings are read through raw pointers when the execute packet is
  # built. A GC compaction that runs after a value was bound, but before the
  # packet is built, must not move them.
  def test_bound_strings_survive_gc_compaction
    skip "GC compaction is not supported" unless GC.respond_to?(:verify_compaction_references)

    stmt = @client.prepare("SELECT ?, ?, ?, ?")

    # Converted last, once the other binds have already been captured.
    compactor = Object.new
    compactor.define_singleton_method(:to_str) do
      if Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.2.0")
        GC.verify_compaction_references(expand_heap: true, toward: :empty)
      else
        GC.verify_compaction_references(double_heap: true, toward: :empty)
      end
      2000.times { "z" * 20 } # reuse the slots the moved objects left behind
      "compacted"
    end

    5.times do
      row = stmt.execute(*movable_binds, compactor).rows.first

      assert_equal ["x" * 20, "y" * 20, BigDecimal("12.34"), "compacted"], row
    end
  end

  def test_prepare_raises_on_incompatible_encoding
    assert_raises(Encoding::CompatibilityError) do
      @client.prepare("SELECT 'é'".encode(Encoding::ISO_8859_1))
    end
  end

  # Every column type, read through the binary protocol, gives the same Ruby
  # value as the text protocol.
  [
    ["default", Trilogy::QUERY_FLAGS_DEFAULT],
    ["cast booleans", Trilogy::QUERY_FLAGS_DEFAULT | Trilogy::QUERY_FLAGS_CAST_BOOLEANS],
    ["bigdecimals", Trilogy::QUERY_FLAGS_DEFAULT | Trilogy::QUERY_FLAGS_CAST_ALL_DECIMALS_TO_BIGDECIMALS],
    ["local timezone", Trilogy::QUERY_FLAGS_DEFAULT | Trilogy::QUERY_FLAGS_LOCAL_TIMEZONE],
    ["flatten rows", Trilogy::QUERY_FLAGS_DEFAULT | Trilogy::QUERY_FLAGS_FLATTEN_ROWS],
    ["no casting", Trilogy::QUERY_FLAGS_NONE],
  ].each do |name, flags|
    define_method("test_results_match_text_protocol_with_#{name.tr(" ", "_")}") do
      insert_all_types

      @client.query_flags = flags
      sql = "SELECT * FROM trilogy_test ORDER BY id"
      expected = @client.query(sql)
      actual = @client.prepare(sql).execute

      assert_equal expected.fields, actual.fields
      if flags & Trilogy::QUERY_FLAGS_FLATTEN_ROWS != 0
        assert_equal expected.rows, actual.rows
      else
        assert_equal expected.rows.size, actual.rows.size
        expected.rows.zip(actual.rows) do |expected_row, actual_row|
          expected.fields.each_with_index do |field, i|
            if flags == Trilogy::QUERY_FLAGS_NONE && %w[float_test float_zero_test double_test].include?(field)
              assert_equal Float(expected_row[i]), Float(actual_row[i]), "#{field} differs"
            elsif expected_row[i].nil?
              assert_nil actual_row[i], "#{field} differs"
            else
              assert_equal expected_row[i], actual_row[i], "#{field} differs"
            end
          end
        end
      end
    end
  end

  [Trilogy::QUERY_FLAGS_DEFAULT, Trilogy::QUERY_FLAGS_NONE].each do |flags|
    define_method("test_floating_point_results_match_text_protocol_with_flags_#{flags}") do
      @client.query(<<~SQL)
        CREATE TEMPORARY TABLE floating_point_results (
          f FLOAT, d DOUBLE, fixed_float FLOAT(20,10), fixed_double DOUBLE(20,10)
        )
      SQL
      values = %w[0.10000000000000002 1.2345678901234567 1.23456789 123456789.1
        0.00001 0.0000001 1e-14 1e-15 1e14 1e15 1e30 -1e30 0 -0.5
        1.125 1.375 2.675 -1.125 -2.675]
      values.each do |value|
        @client.query("INSERT INTO floating_point_results VALUES (#{([value] * 4).join(',')})")
      end
      @client.query_flags = flags
      sql = "SELECT * FROM floating_point_results"
      text = @client.query(sql).rows
      binary = @client.prepare(sql).execute.rows
      text.zip(binary).each do |expected, actual|
        # Unrestricted columns agree numerically in either casting mode.
        assert_equal expected.take(2).map { |v| Float(v) }, actual.take(2).map { |v| Float(v) }
      end
      @client.query_flags = Trilogy::QUERY_FLAGS_DEFAULT
      cast = @client.prepare(sql).execute.rows
      @client.query_flags = Trilogy::QUERY_FLAGS_NONE
      uncast = @client.prepare(sql).execute.rows
      assert_equal cast, uncast.map { |row| row.map { |v| Float(v) } }
      # Fixed-scale FLOAT uses six digits, DOUBLE keeps the wire precision.
      assert_equal 1.23457, cast[1][2]
      assert_equal 1.2345678901000001, cast[1][3]
    end
  end

  def test_unrestricted_double_extremes_match_text_protocol
    @client.query("CREATE TEMPORARY TABLE double_extremes (v DOUBLE)")
    insert = @client.prepare("INSERT INTO double_extremes VALUES (?)")
    [Float::MAX, Float::MIN, 5e-324, 1e-320, 0.0, -0.0].each { |value| insert.execute(value) }
    select = @client.prepare("SELECT v FROM double_extremes")
    [Trilogy::QUERY_FLAGS_DEFAULT, Trilogy::QUERY_FLAGS_NONE].each do |flags|
      @client.query_flags = flags
      expected = @client.query("SELECT v FROM double_extremes").rows
      actual = select.execute.rows
      if flags == Trilogy::QUERY_FLAGS_NONE
        assert_equal expected.flatten.map { |v| Float(v) }, actual.flatten.map { |v| Float(v) }
      else
        assert_equal expected, actual
      end
    end
  end

  def test_prepare_spanning_protocol_packets
    previous_max = @client.query("SELECT @@GLOBAL.max_allowed_packet").rows.first.first
    @client.query("SET GLOBAL max_allowed_packet = #{32 * 1024 * 1024}")
    client = new_tcp_client
    # COM_STMT_PREPARE adds one byte. Exercise the exact full-packet boundary
    # (which requires an empty continuation packet), and a nonempty continuation.
    [0xFFFFFF - 1, 0xFFFFFF, 17 * 1024 * 1024].each do |sql_size|
      sql = "SELECT 1 /*" + "x" * (sql_size - "SELECT 1 /**/".bytesize) + "*/"
      stmt = client.prepare(sql)
      assert_equal [[1]], stmt.execute.rows
      stmt.close
      assert client.ping
    end
  ensure
    client&.close
    @client.query("SET GLOBAL max_allowed_packet = #{previous_max}") if previous_max
  end

  def test_no_cast_preserves_a_wide_fixed_point_double
    @client.query("CREATE TEMPORARY TABLE wide_double (v DOUBLE(100,2))")
    @client.query("INSERT INTO wide_double VALUES (POW(2, 240))")
    @client.query_flags = Trilogy::QUERY_FLAGS_NONE
    sql = "SELECT v FROM wide_double"
    assert_equal Float(@client.query(sql).rows.first.first), Float(@client.prepare(sql).execute.rows.first.first)
    @client.query_flags = Trilogy::QUERY_FLAGS_DEFAULT
    # The text caster rejects this value because it exceeds CAST_STACK_SIZE.
    assert_equal [[2.0**240]], @client.prepare(sql).execute.rows
  end

  def test_full_precision_computed_double
    @client.query("CREATE TEMPORARY TABLE double_quotient (a DOUBLE(10,1), b DOUBLE(10,1))")
    @client.query("INSERT INTO double_quotient VALUES (0.3, 20000)")
    assert_equal [[0.3 / 20000.0]], @client.prepare("SELECT a / b FROM double_quotient").execute.rows
  end

  def test_time_values_out_of_text_cast_range_are_nil
    stmt = @client.prepare("SELECT CAST('-01:00:00' AS TIME), CAST('120:00:00' AS TIME), CAST('23:59:59' AS TIME)")

    assert_equal [[nil, nil, Time.utc(2000, 1, 1, 23, 59, 59)]], stmt.execute.rows
  end

  def test_result_columns_can_change_between_executions
    @client.query("INSERT INTO trilogy_test (int_test) VALUES (1)")
    stmt = @client.prepare("SELECT * FROM trilogy_test")
    columns = stmt.execute.fields.size

    @client.query("ALTER TABLE trilogy_test ADD COLUMN extra_test INT DEFAULT 7")
    result = stmt.execute

    assert_equal columns + 1, result.fields.size
    assert_equal 7, result.rows.first.last
  end

  def test_call_with_multiple_result_sets
    @client.query("DROP PROCEDURE IF EXISTS trilogy_test_proc")
    @client.query(<<-SQL)
      CREATE PROCEDURE trilogy_test_proc(IN x INT)
      BEGIN
        SELECT x AS first;
        SELECT x + 1 AS second;
      END
    SQL

    stmt = @client.prepare("CALL trilogy_test_proc(?)")
    result = stmt.execute(1)

    assert_equal ["first"], result.fields
    assert_equal [[1]], result.rows
    refute_predicate @client, :more_results_exist?
    assert_equal [[2]], stmt.execute(2).rows
    assert_equal [[1]], @client.query("SELECT 1").rows
  ensure
    @client.query("DROP PROCEDURE IF EXISTS trilogy_test_proc")
  end

  def test_error_in_a_later_call_result_keeps_the_connection_usable
    @client.query("DROP PROCEDURE IF EXISTS trilogy_test_error_proc")
    @client.query(<<~SQL)
      CREATE PROCEDURE trilogy_test_error_proc()
      BEGIN
        SELECT 1;
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'later result failed';
      END
    SQL
    stmt = @client.prepare("CALL trilogy_test_error_proc()")

    error = assert_raises(Trilogy::ProtocolError) { stmt.execute }
    assert_equal 1644, error.error_code
    refute_predicate @client, :more_results_exist?
    assert_equal [[2]], @client.query("SELECT 2").rows
    assert_nil stmt.close
  ensure
    @client.query("DROP PROCEDURE IF EXISTS trilogy_test_error_proc")
  end

  def test_close
    stmt = @client.prepare("SELECT ?")
    before = stmt_close_count

    assert_nil stmt.close
    assert_predicate stmt, :closed?
    assert_equal before + 1, stmt_close_count

    # Closing twice is fine and doesn't send anything
    stmt.close
    assert_equal before + 1, stmt_close_count
  end

  def test_closing_a_statement_preserves_unread_results
    client = new_tcp_client(multi_statement: true)
    closing = client.prepare("SELECT 0")
    other = client.prepare("SELECT 3")
    before = stmt_close_count(client)
    assert_equal [[1]], client.query("SELECT 1; SELECT 2").rows

    closing.close
    closing.close
    assert_predicate closing, :closed?
    assert_equal 1, client.send(:pending_statement_closes)
    assert_raises(Trilogy::QueryError) { client.prepare("SELECT 4") }
    assert_raises(Trilogy::QueryError) { other.execute }
    assert_equal [[2]], client.next_result.rows

    assert_equal [[3]], other.execute.rows
    assert_equal 0, client.send(:pending_statement_closes)
    assert_equal before + 1, stmt_close_count(client)
  ensure
    client&.close
  end

  def test_execute_closed_statement
    stmt = @client.prepare("SELECT ?")
    stmt.close

    err = assert_raises(Trilogy::QueryError) { stmt.execute(1) }
    assert_includes err.message, "closed statement"
  end

  def test_statements_are_closed_when_connection_closes
    stmt = @client.prepare("SELECT ?")
    @client.close

    assert_predicate stmt, :closed?
    assert_raises(Trilogy::ConnectionClosed) { stmt.execute(1) }
    assert_nil stmt.close
  end

  def test_statements_are_closed_when_connection_is_discarded
    client = new_tcp_client
    stmt = client.prepare("SELECT ?")
    client.discard!

    assert_predicate stmt, :closed?
    assert_equal 0, client.send(:pending_statement_closes)
  end

  def test_prepare_on_closed_connection
    @client.close

    assert_raises(Trilogy::ConnectionClosed) { @client.prepare("SELECT 1") }
  end

  def test_garbage_collected_statement_is_closed_before_next_command
    before = stmt_close_count

    prepare_and_drop(@client, 10)
    GC.start
    GC.start

    pending = @client.send(:pending_statement_closes)
    assert_operator pending, :>, 0, "expected garbage collected statements to be queued"

    # The queued closes go out ahead of this query, with no extra round trip.
    after = stmt_close_count
    assert_equal 0, @client.send(:pending_statement_closes)
    assert_operator after - before, :>=, pending
  end

  def test_garbage_collected_statements_are_closed_before_prepare_and_execute
    stmt = @client.prepare("SELECT ?")

    prepare_and_drop(@client, 5)
    GC.start
    refute_equal 0, @client.send(:pending_statement_closes)

    stmt.execute(1)
    assert_equal 0, @client.send(:pending_statement_closes)

    prepare_and_drop(@client, 5)
    GC.start
    refute_equal 0, @client.send(:pending_statement_closes)

    @client.prepare("SELECT 1")
    assert_equal 0, @client.send(:pending_statement_closes)
  end

  def test_explicitly_closed_statement_is_not_closed_again_on_gc
    before = stmt_close_count

    prepare_and_drop(@client, 5, close: true)
    GC.start

    assert_equal 0, @client.send(:pending_statement_closes)
    assert_equal before + 5, stmt_close_count
  end

  def test_closing_connection_drops_pending_closes
    client = new_tcp_client
    prepare_and_drop(client, 5)
    GC.start
    refute_equal 0, client.send(:pending_statement_closes)

    client.close

    assert_equal 0, client.send(:pending_statement_closes)
  end

  def test_connection_and_statements_garbage_collected_together
    # Ruby frees unreachable objects in any order. Either the connection or its
    # statements may go first; neither order may crash or touch freed memory.
    20.times do
      client = new_tcp_client
      5.times { client.prepare("SELECT ?") }
      client = nil
      GC.start
    end

    20.times do
      stmts = new_tcp_client.then { |client| Array.new(5) { client.prepare("SELECT ?") } }
      stmts = nil
      GC.start
    end

    assert_equal [[1]], @client.query("SELECT 1").rows
  end

  def test_statement_keeps_connection_alive
    stmt = new_tcp_client.prepare("SELECT ?")
    GC.start

    refute_predicate stmt, :closed?
    assert_equal [[1]], stmt.execute(1).rows
  ensure
    stmt&.connection&.close
  end

  def test_execute_takes_the_connection_lock
    stmt = @client.prepare("SELECT ?")
    mutex = @client.instance_variable_get(:@mutex)

    mutex.lock
    begin
      Thread.new do
        assert_raises(Trilogy::SynchronizationError) { stmt.execute(1) }
        assert_raises(Trilogy::SynchronizationError) { stmt.close }
      end.join
    ensure
      mutex.unlock
    end

    assert_equal [[1]], stmt.execute(1).rows
  end

  private

  def with_binary_row(type, microseconds)
    listener = TCPServer.new("127.0.0.1", 0)
    relay = Thread.new do
      downstream = listener.accept
      upstream = TCPSocket.new(DEFAULT_HOST, DEFAULT_PORT)
      executing = false
      loop do
        IO.select([downstream, upstream]).first.each do |source|
          header = source.read(4)
          raise EOFError if header.nil?
          length = header.unpack1("V") & 0xFFFFFF
          payload = source.read(length)
          if source == downstream
            executing = payload.getbyte(0) == 0x17
            upstream.write(header + payload)
          else
            if executing && payload.getbyte(0) == 0 && payload.bytesize == (type == "TIME" ? 15 : 14)
              payload[-4, 4] = [microseconds].pack("V")
            end
            downstream.write(header + payload)
          end
        end
      end
    rescue EOFError, Errno::ECONNRESET
      # The client closes the relay when the assertion is finished.
    ensure
      downstream&.close
      upstream&.close
    end
    client = new_tcp_client(host: "127.0.0.1", port: listener.addr[1], database: "test", ssl_mode: Trilogy::SSL_DISABLED)
    client.query("CREATE TEMPORARY TABLE invalid_temporal (v #{type}(6))")
    client.query("INSERT INTO invalid_temporal VALUES ('#{type == "TIME" ? "12:34:56.123456" : "2024-01-15 12:34:56.123456"}')")
    stmt = client.prepare("SELECT v FROM invalid_temporal")
    yield client, stmt
  ensure
    client&.close
    relay&.kill
    relay&.join
    listener&.close
  end

  def stmt_close_count(client = @client)
    client.query("SHOW SESSION STATUS LIKE 'Com_stmt_close'").rows.first[1].to_i
  end

  # Built in their own frame so nothing on the caller's stack pins them: short
  # strings are stored inside their object slot, so moving the object moves the
  # bytes.
  def movable_binds
    ["x" * 20, ("y" * 20).freeze, BigDecimal("12.34")]
  end

  def prepare_and_drop(client, count, close: false)
    count.times do
      stmt = client.prepare("SELECT ?")
      stmt.close if close
    end
    nil
  end

  def insert_all_types
    @client.query(<<-SQL)
      INSERT INTO trilogy_test (
        null_test, bit_test, single_bit_test, tiny_int_test, bool_cast_test, small_int_test, medium_int_test,
        int_test, big_int_test, unsigned_big_int_test, float_test, float_zero_test, double_test, decimal_test,
        decimal_zero_test, date_test, date_time_test, date_time_with_precision_test, time_with_precision_test,
        timestamp_test, time_test, year_test, char_test, varchar_test, binary_test, varbinary_test,
        tiny_blob_test, tiny_text_test, blob_test, text_test, medium_blob_test, medium_text_test,
        long_blob_test, long_text_test, enum_test, set_test
      ) VALUES (
        NULL, b'101', b'1', -12, 1, -1234, -123456, -12345678, -1234567890123, 18446744073709551615, 12.34, 0,
        56.78, 12.34, 0, '1980-08-27', '2011-11-12 13:14:15', '2011-11-12 13:14:15.123456', '13:14:15.654321',
        '2012-01-02 03:04:05', '23:59:59', 2023, 'char', 'varchar', 'binary', 'varbinary',
        'tinyblob', 'tinytext', 'blob', 'text', 'mediumblob', 'mediumtext', 'longblob', 'longtext', 'val2', 'val1,val2'
      ), (
        NULL, b'0', b'0', 127, 0, 32767, 8388607, 2147483647, 9223372036854775807, 0, -0.5, 1.5,
        -1.25, -99.5, 7, '0000-00-00', '0000-00-00 00:00:00', '1999-12-31 23:59:59.000001', '00:00:00.5',
        '1999-12-31 23:59:59', '00:00:00', 1999, '', '', '', '',
        '', '', '', '', '', '', '', '', 'val1', ''
      )
    SQL
  end
end
