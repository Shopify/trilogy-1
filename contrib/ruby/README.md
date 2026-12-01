# trilogy

Ruby bindings to the Trilogy client library

## Installation

Add this line to your application's Gemfile:

``` ruby
gem 'trilogy'
```

And then execute:

```
$ bundle install
```

Or install it yourself as:

```
$ gem install trilogy
```

## Usage

``` ruby
client = Trilogy.new(host: "127.0.0.1", port: 3306, username: "root", read_timeout: 2)
if client.ping
  client.change_db "mydb"

  result = client.query("SELECT id, created_at FROM users LIMIT 10")
  result.each_hash do |user|
    p user
  end
end
```

### Processing multiple result sets

In order to send and receive multiple result sets, pass the `multi_statement` option when connecting.
`Trilogy#more_results_exist?` will return true if more results exist, false if no more results exist, or raise
an error if the respective query errored. `Trilogy#next_result` will retrieve the next result set, or return nil
if no more results exist.

``` ruby
client = Trilogy.new(host: "127.0.0.1", port: 3306, username: "root", read_timeout: 2, multi_statement: true)

results = []
results << client.query("SELECT name FROM users WHERE id = 1; SELECT name FROM users WHERE id = 2")
results << client.next_result while client.more_results_exist?
```

### Prepared statements

`Trilogy#prepare` prepares a statement on the server and returns a `Trilogy::Statement`. Use `?` placeholders for
parameters and pass their values to `Trilogy::Statement#execute`, which returns a `Trilogy::Result`.

``` ruby
statement = client.prepare("SELECT * FROM users WHERE id >= ? AND name LIKE ?")
result = statement.execute(1, "Joe%")
result = statement.execute(10, "Ann%")

statement.close
```

Parameters can be `nil`, `true`/`false`, `Integer`, `Float`, `String`, `BigDecimal`, `Time`, `DateTime` or `Date`.
Strings are converted to the connection encoding; binary strings are sent as they are. An `Integer` outside the
64-bit range is sent as a `DECIMAL`, the type MySQL gives the same number in a text query, so it compares the same way
as it would with `Trilogy#query`. Selecting one back returns an equal `BigDecimal`. Results are cast the same way
as `Trilogy#query` results and honour `query_flags`, except for floating-point values as described below.
`Time` and `DateTime` parameters are converted to UTC before binding, or to the local time zone when
`QUERY_FLAGS_LOCAL_TIMEZONE` is set. `Date` parameters are unchanged.

`prepare` raises unless the server supports `CLIENT_DEPRECATE_EOF`. For a `CALL`, only the first result set
is returned; subsequent result sets are discarded.

With casting enabled, `DOUBLE` results preserve the full precision sent by the server and `FLOAT` results
are rounded to six significant digits. Fixed-scale columns and expressions (such as `DOUBLE(M,D)` and
`col_a / col_b`) therefore return full precision, rather than the value truncated to `D` decimals by
`Trilogy#query`. A `FLOAT(M,D)` with more than six significant digits is rounded to six, where
`query` may show float noise (for example, `87723.2` versus `87723.20312`).

With casting disabled, Trilogy formats `DOUBLE` with the shortest of `%.15g`, `%.16g` and `%.17g` that
round-trips to the original double, and `FLOAT` with `%.6g`. Notation and trailing zeros may differ from
the server's text protocol (`"1e-05"` versus `"0.00001"`, or `"56.78"` versus `"56.780"`), but each
string parses to the same number as with casting enabled. Non-finite values are returned as Ruby floats
with casting enabled, and as `"0"` with casting disabled.

A statement belongs to the connection that prepared it and uses that connection's lock. Consume unread result sets
with `next_result` or `abandon_results!` before starting another command. You can still call `Trilogy::Statement#close`
while results are pending: the statement is closed locally immediately, and its server-side close is queued until
the next command. Garbage-collected statements are queued the same way. Sending these closes needs no extra round trip.
`Statement#close` returns `nil` even when the connection is broken.
Closing the connection releases all its statements on the server, and `Trilogy::Statement#closed?` returns true.

## Building
You should use the rake commands to build/install/release the gem
For instance:
```shell
bundle exec rake build
```

## Contributing

The official Ruby bindings are inside of the canonical trilogy repository itself.

1. Fork it ( https://github.com/trilogy-libraries/trilogy/fork )
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## mysql2 gem compatibility

The trilogy API was heavily inspired by the mysql2 gem but has a few notable
differences:

* The `query_flags` don't inherit from the connection options hash.
  This means that options like turning on/of casting will need to be set before
  a query and not passed in at connect time.
* For performance reasons there is no `application_timezone` query option. If
  casting is enabled and your database timezone is different than what the
  application is expecting you'll need to do the conversion yourself later.
* While we still tag strings with the encoding configured on the field they came
  from - for performance reasons no automatic transcoding into
  `Encoding.default_internal` is done. Similarly to not automatically converting
  Time objects from `database_timezone` into `application_timezone`, we leave
  the transcoding step up to the caller.
* There is no `as` query option. Calling `Trilogy::Result#each` will yield an array
  of row values. If you want a hash you should use `Trilogy::Result#each_hash`.
* The default `connect_timeout` is 5 seconds, while mysql2 defaults to 120 seconds.
  Pass `connect_timeout: nil` to disable the timeout.
