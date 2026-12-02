# frozen_string_literal: true

require "date"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "tempfile"
require "time"
require "uri"
require "yaml"
require "zlib"

module AxumDsl
  # Rails / Nails parity testing toolkit: deterministic YAML fixtures with SQLite loading,
  # thread-local time travel, cookie-jar HTTP integration client, and Rails-style assertions.
  # Uses only Ruby stdlib + Minitest (zero external gems).
  module TestRunner
    CLOCK_KEY = :axum_dsl_test_runner_clock
    UNSET = Object.new.freeze

    class << self
      def current_time
        clock = Thread.current[CLOCK_KEY]
        clock ? clock.call.utc : Time.now.utc
      end

      def with_clock(clock_proc)
        previous = Thread.current[CLOCK_KEY]
        Thread.current[CLOCK_KEY] = clock_proc
        yield
      ensure
        Thread.current[CLOCK_KEY] = previous
      end

      def coerce_time(value)
        case value
        when Time
          value.utc
        when DateTime
          value.to_time.utc
        when Date
          Time.utc(value.year, value.month, value.day)
        when Numeric
          Time.at(value).utc
        when String
          Time.parse(value).utc
        else
          raise ArgumentError, "cannot coerce #{value.class} to Time"
        end
      end
    end

    # Thread-local clock overrides for deterministic tests and fixture templates.
    module TimeHelpers
      def current_time
        AxumDsl::TestRunner.current_time
      end

      def freeze_time(at = nil, &block)
        frozen = at.nil? ? AxumDsl::TestRunner.current_time : AxumDsl::TestRunner.coerce_time(at)
        clock = -> { frozen }
        if block
          AxumDsl::TestRunner.with_clock(clock) { block.call(frozen) }
        else
          Thread.current[CLOCK_KEY] = clock
          frozen
        end
      end

      def travel(seconds, &block)
        offset = seconds.to_f
        outer = Thread.current[CLOCK_KEY] || -> { Time.now.utc }
        clock = -> { outer.call + offset }
        if block
          AxumDsl::TestRunner.with_clock(clock) { block.call(clock.call) }
        else
          Thread.current[CLOCK_KEY] = clock
          clock.call
        end
      end

      def travel_to(time, &block)
        target = AxumDsl::TestRunner.coerce_time(time)
        clock = -> { target }
        if block
          AxumDsl::TestRunner.with_clock(clock) { block.call(target) }
        else
          Thread.current[CLOCK_KEY] = clock
          target
        end
      end

      def travel_back
        Thread.current[CLOCK_KEY] = nil
      end
    end

    extend TimeHelpers

    # Deterministic Rails/Nails-style YAML fixture loader, template evaluator, SQL generator,
    # and per-test SQLite loader.
    module Fixtures
      MAX_ID = (1 << 30) - 1

      UNIT_SECONDS = {
        "second" => 1, "seconds" => 1,
        "minute" => 60, "minutes" => 60,
        "hour" => 3_600, "hours" => 3_600,
        "day" => 86_400, "days" => 86_400,
        "week" => 604_800, "weeks" => 604_800,
        "month" => 2_592_000, "months" => 2_592_000,
        "year" => 31_536_000, "years" => 31_536_000
      }.freeze

      IRREGULAR_PLURALS = {
        "person" => "people",
        "child" => "children",
        "man" => "men",
        "woman" => "women"
      }.freeze

      class TemplateError < StandardError; end
      class SqliteError < StandardError; end

      # Loaded set of tables (table_name => { label => resolved_row_hash }).
      class FixtureSet
        attr_reader :tables

        def initialize(tables)
          @tables = tables
        end

        def [](table_name)
          @tables[table_name.to_s]
        end

        def fixture(table_name, label)
          table = @tables[table_name.to_s]
          return nil unless table

          table[label.to_s]
        end

        def id_for(table_name, label)
          row = fixture(table_name, label)
          row ? row["id"] : Fixtures.identify(label)
        end

        def sql_statements(delete_first: true)
          Fixtures.sql_statements(@tables, delete_first: delete_first)
        end

        def to_sql(delete_first: true)
          Fixtures.to_sql(@tables, delete_first: delete_first)
        end

        def load_sqlite!(db_path, schema_sql: nil)
          Fixtures.load_sqlite!(db_path, self, schema_sql: schema_sql)
        end
      end

      class << self
        # Stable positive integer ID derived via CRC32, matching Rails/Nails fixture IDs.
        def identify(label)
          id = Zlib.crc32(label.to_s) % MAX_ID
          id.zero? ? 1 : id
        end

        def pluralize(word)
          s = word.to_s
          return IRREGULAR_PLURALS[s] if IRREGULAR_PLURALS.key?(s)
          return "#{s[0..-2]}ies" if s.match?(/[^aeiouy]y\z/)
          return "#{s}es" if s.match?(/(s|x|z|ch|sh)\z/)

          "#{s}s"
        end

        def eval_template(value, clock: nil)
          case value
          when String
            return value unless value.include?("{{")

            now = clock ? clock.call.utc : AxumDsl::TestRunner.current_time
            if (m = value.match(/\A\{\{\s*(.+?)\s*\}\}\z/))
              eval_expression(m[1], now)
            else
              value.gsub(/\{\{\s*(.+?)\s*\}\}/) { eval_expression(Regexp.last_match(1), now).to_s }
            end
          when Array
            value.map { |v| eval_template(v, clock: clock) }
          when Hash
            value.each_with_object({}) { |(k, v), out| out[k.to_s] = eval_template(v, clock: clock) }
          else
            value
          end
        end

        # Parse a single table YAML into { label => row_hash }.
        def parse(table_name, yaml_str, associations: nil, columns: nil, auto_id: true, known_tables: nil, clock: nil)
          raw = YAML.safe_load(yaml_str.to_s, permitted_classes: [Date, Time, Symbol], aliases: true) || {}
          unless raw.is_a?(Hash)
            raise ArgumentError, "fixture YAML for #{table_name} must be a mapping of label => attributes"
          end

          rows = {}
          raw.each do |label, attrs|
            next if label.to_s == "DEFAULTS"

            row = {}
            (attrs || {}).each do |k, v|
              row[k.to_s] = eval_template(v, clock: clock)
            end
            row["id"] = identify(label) if auto_id && !row.key?("id")
            rows[label.to_s] = row
          end

          tables_ctx = (known_tables || {}).merge(table_name.to_s => rows)
          resolve_table_associations!(rows, tables_ctx, associations: associations, columns: columns)
          rows
        end

        def load_file(path, table_name: nil, associations: nil, columns: nil, auto_id: true, known_tables: nil, clock: nil)
          tbl = (table_name || File.basename(path, File.extname(path))).to_s
          parse(tbl, File.read(path, encoding: "UTF-8"),
                associations: associations, columns: columns, auto_id: auto_id,
                known_tables: known_tables, clock: clock)
        end

        # Load all *.yml files in dir (typically test/fixtures) and resolve cross-table FKs.
        def load_dir(dir, associations: nil, schema: nil, auto_id: true, clock: nil)
          files = Dir.glob(File.join(dir, "*.yml")).sort
          tables = {}

          # Pass 1: parse all tables, evaluate templates, assign deterministic IDs.
          files.each do |path|
            table_name = File.basename(path, ".yml")
            raw = YAML.safe_load(File.read(path, encoding: "UTF-8"),
                                 permitted_classes: [Date, Time, Symbol], aliases: true) || {}
            rows = {}
            raw.each do |label, attrs|
              next if label.to_s == "DEFAULTS"

              row = {}
              (attrs || {}).each { |k, v| row[k.to_s] = eval_template(v, clock: clock) }
              row["id"] = identify(label) if auto_id && !row.key?("id")
              rows[label.to_s] = row
            end
            tables[table_name] = rows
          end

          # Pass 2: resolve associations across all loaded tables.
          assoc_by_table = normalize_dir_associations(associations)
          schema_by_table = (schema || {}).each_with_object({}) { |(k, v), h| h[k.to_s] = v.map(&:to_s) }
          tables.each do |table_name, rows|
            table_assocs = assoc_by_table[table_name] || assoc_by_table["*"]
            table_cols = schema_by_table[table_name]
            resolve_table_associations!(rows, tables, associations: table_assocs, columns: table_cols)
          end

          FixtureSet.new(tables)
        end

        def quote_ident(name)
          "\"#{name.to_s.gsub('"', '""')}\""
        end

        def quote_value(val)
          case val
          when nil
            "NULL"
          when true
            "1"
          when false
            "0"
          when Integer
            val.to_s
          when Float
            raise ArgumentError, "cannot quote non-finite float: #{val}" unless val.finite?

            val.to_s
          when Time
            "'#{val.utc.strftime("%Y-%m-%dT%H:%M:%SZ")}'"
          when Date
            "'#{val.strftime("%Y-%m-%d")}'"
          when Hash, Array
            "'#{JSON.generate(val).gsub("'", "''")}'"
          else
            s = val.to_s.delete("\0")
            "'#{s.gsub("'", "''")}'"
          end
        end

        def insert_sql(table_name, row)
          cols = row.keys.map { |c| quote_ident(c) }.join(", ")
          vals = row.values.map { |v| quote_value(v) }.join(", ")
          "INSERT INTO #{quote_ident(table_name)} (#{cols}) VALUES (#{vals});"
        end

        def sql_statements(tables_or_set, delete_first: true)
          tables = tables_or_set.is_a?(FixtureSet) ? tables_or_set.tables : tables_or_set
          stmts = []
          tables.each do |table_name, rows|
            stmts << "DELETE FROM #{quote_ident(table_name)};" if delete_first
            rows.each_value do |row|
              next if row.empty?

              stmts << insert_sql(table_name, row)
            end
          end
          stmts
        end

        def to_sql(tables_or_set, delete_first: true)
          stmts = sql_statements(tables_or_set, delete_first: delete_first)
          stmts.empty? ? "" : "#{stmts.join("\n")}\n"
        end

        def sqlite3_cli
          ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
            candidate = File.join(dir, "sqlite3")
            return candidate if File.file?(candidate) && File.executable?(candidate)
          end
          nil
        end

        def sqlite3_available?
          return true if sqlite3_cli

          begin
            require "sqlite3"
            true
          rescue LoadError
            false
          end
        end

        def exec_sqlite!(db_path, sql)
          if (cli = sqlite3_cli)
            out, err, status = Open3.capture3(cli, db_path.to_s, stdin_data: sql)
            raise SqliteError, "sqlite3 failed (exit #{status.exitstatus}): #{err.strip}" unless status.success?

            return out
          end

          begin
            require "sqlite3"
          rescue LoadError
            raise SqliteError, "neither sqlite3 CLI nor ruby sqlite3 gem is available"
          end

          db = SQLite3::Database.new(db_path.to_s)
          begin
            db.execute_batch(sql)
          ensure
            db.close
          end
        end

        def load_sqlite!(db_path, fixtures_or_dir, schema_sql: nil, associations: nil, schema: nil)
          fixture_set =
            case fixtures_or_dir
            when FixtureSet
              fixtures_or_dir
            when String
              load_dir(fixtures_or_dir, associations: associations, schema: schema)
            when Hash
              FixtureSet.new(fixtures_or_dir)
            else
              raise ArgumentError, "expected FixtureSet, directory path, or Hash"
            end

          FileUtils.mkdir_p(File.dirname(db_path)) unless db_path == ":memory:"
          parts = ["PRAGMA foreign_keys = OFF;"]
          parts << schema_sql.to_s if schema_sql && !schema_sql.to_s.strip.empty?
          parts << "BEGIN TRANSACTION;"
          parts << fixture_set.to_sql(delete_first: true)
          parts << "COMMIT;"
          parts << "PRAGMA foreign_keys = ON;"
          exec_sqlite!(db_path, "#{parts.join("\n")}\n")
          fixture_set
        end

        def with_test_db(schema_sql: nil, fixtures_dir: nil, fixtures: nil, associations: nil, schema: nil)
          dir = Dir.mktmpdir("axum_dsl_test_db_")
          db_path = File.join(dir, "test.sqlite3")
          source = fixtures || fixtures_dir || FixtureSet.new({})
          fixture_set = load_sqlite!(db_path, source, schema_sql: schema_sql, associations: associations, schema: schema)
          yield db_path, fixture_set
        ensure
          FileUtils.rm_rf(dir) if dir
        end

        private

        def eval_expression(expr, now)
          case expr.strip
          when "now"
            now.strftime("%Y-%m-%dT%H:%M:%SZ")
          when "today"
            now.strftime("%Y-%m-%d")
          when "tomorrow"
            (now + 86_400).strftime("%Y-%m-%d")
          when "yesterday"
            (now - 86_400).strftime("%Y-%m-%d")
          when /\A(\d+)\.([a-z]+)\.(ago|from_now)\z/
            amount = Regexp.last_match(1).to_i
            unit = Regexp.last_match(2)
            direction = Regexp.last_match(3)
            secs = UNIT_SECONDS[unit]
            raise TemplateError, "unknown time unit '#{unit}' in fixture template: {{ #{expr} }}" unless secs

            delta = amount * secs
            target = direction == "ago" ? (now - delta) : (now + delta)
            target.strftime("%Y-%m-%dT%H:%M:%SZ")
          when /\A(?:identify|id)\(\s*:?["']?([A-Za-z0-9_.-]+)["']?\s*\)\z/
            identify(Regexp.last_match(1))
          else
            raise TemplateError, "unknown fixture template expression: {{ #{expr} }}"
          end
        end

        def normalize_dir_associations(associations)
          return {} if associations.nil?
          return { "*" => associations } if associations.is_a?(Array)

          if associations.is_a?(Hash) && associations.values.all? { |v| v.is_a?(Hash) || v.is_a?(Array) }
            associations.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
          else
            { "*" => associations }
          end
        end

        def resolve_table_associations!(rows, tables, associations: nil, columns: nil)
          assoc_map = normalize_table_associations(associations, tables)
          col_set = columns ? columns.map(&:to_s) : nil

          rows.each_value do |row|
            replacements = {}
            row.each do |key, val|
              next if key == "id" || key.end_with?("_id")

              fk_col = "#{key}_id"
              target_table = nil

              if assoc_map.key?(key)
                target_table = assoc_map[key]
              elsif col_set && !col_set.include?(key) && col_set.include?(fk_col)
                target_table = find_target_table(key, tables)
              elsif !row.key?(fk_col)
                candidate = find_target_table(key, tables)
                if candidate && (val.nil? || ((val.is_a?(String) || val.is_a?(Symbol)) && tables[candidate].key?(val.to_s)))
                  target_table = candidate
                end
              end

              next unless target_table || (col_set && !col_set.include?(key) && col_set.include?(fk_col))

              replacements[key] = [fk_col, resolve_fk_value(val, target_table, tables)]
            end

            next if replacements.empty?

            rebuilt = {}
            row.each do |k, v|
              if (rep = replacements[k])
                rebuilt[rep[0]] = rep[1]
              else
                rebuilt[k] = v
              end
            end
            row.replace(rebuilt)
          end
        end

        def normalize_table_associations(associations, tables)
          case associations
          when nil
            {}
          when Array
            associations.each_with_object({}) do |name, h|
              s = name.to_s
              h[s] = find_target_table(s, tables) || pluralize(s)
            end
          when Hash
            associations.each_with_object({}) do |(k, v), h|
              t = v.to_s
              h[k.to_s] = tables.key?(t) ? t : pluralize(t)
            end
          else
            raise ArgumentError, "associations must be Array or Hash"
          end
        end

        def find_target_table(key, tables)
          return nil unless tables

          return key if tables.key?(key)

          plural = pluralize(key)
          return plural if tables.key?(plural)

          nil
        end

        def resolve_fk_value(val, target_table, tables)
          return nil if val.nil?
          return val if val.is_a?(Integer)

          if target_table && tables && (row = tables.dig(target_table, val.to_s)) && row.key?("id")
            row["id"]
          else
            identify(val)
          end
        end
      end
    end

    # Tolerant pure-Ruby HTML5 DOM parser for assert_select (handles void tags and boolean attributes).
    module HtmlParser
      VOID_TAGS = %w[area base br col embed hr img input link meta param source track wbr].freeze
      RAW_TEXT_TAGS = %w[script style].freeze

      ENTITIES = {
        "amp" => "&",
        "lt" => "<",
        "gt" => ">",
        "quot" => '"',
        "apos" => "'",
        "nbsp" => " "
      }.freeze

      Node = Struct.new(:tag, :attrs, :children, :parent, :text_content, keyword_init: true) do
        def text?
          tag.nil?
        end

        def element?
          !tag.nil?
        end

        def text
          return text_content.to_s if text?

          children.map(&:text).join
        end

        def normalized_text
          text.gsub(/\s+/, " ").strip
        end

        def classes
          attrs["class"].to_s.split(/\s+/).reject(&:empty?)
        end

        def id
          attrs["id"]
        end

        def descendants(&block)
          return enum_for(:descendants) unless block

          children.each do |child|
            next unless child.element?

            block.call(child)
            child.descendants(&block)
          end
        end
      end

      class << self
        def decode_entities(str)
          return "" if str.nil?

          str.gsub(/&(?:#x([0-9a-fA-F]+)|#(\d+)|([a-zA-Z]+));/) do
            if Regexp.last_match(1)
              Regexp.last_match(1).to_i(16).chr(Encoding::UTF_8)
            elsif Regexp.last_match(2)
              Regexp.last_match(2).to_i(10).chr(Encoding::UTF_8)
            else
              ENTITIES[Regexp.last_match(3)] || Regexp.last_match(0)
            end
          rescue RangeError
            Regexp.last_match(0)
          end
        end

        def parse(html)
          root = Node.new(tag: :document, attrs: {}, children: [])
          stack = [root]
          src = html.to_s
          pos = 0
          len = src.length

          while pos < len
            lt = src.index("<", pos)
            if lt.nil?
              append_text(stack.last, src[pos..])
              break
            end

            append_text(stack.last, src[pos...lt]) if lt > pos

            if src[lt, 4] == "<!--"
              close = src.index("-->", lt + 4)
              pos = close ? close + 3 : len
            elsif src[lt, 2] == "<!" || src[lt, 2] == "<?"
              gt = src.index(">", lt + 2)
              pos = gt ? gt + 1 : len
            elsif src[lt, 2] == "</"
              gt = src.index(">", lt + 2)
              break unless gt

              close_tag = src[(lt + 2)...gt].strip.downcase
              idx = stack.rindex { |n| n.tag == close_tag }
              stack.slice!(idx..) if idx && idx > 0
              pos = gt + 1
            else
              tag_end = find_tag_end(src, lt + 1)
              if tag_end.nil?
                append_text(stack.last, src[lt..])
                break
              end

              raw_tag = src[(lt + 1)...tag_end]
              self_closing = raw_tag.end_with?("/")
              raw_tag = raw_tag[0...-1] if self_closing
              tag_name, attrs = parse_open_tag(raw_tag)

              if tag_name.nil?
                append_text(stack.last, src[lt..tag_end])
                pos = tag_end + 1
                next
              end

              node = Node.new(tag: tag_name, attrs: attrs, children: [], parent: stack.last)
              stack.last.children << node
              pos = tag_end + 1

              if RAW_TEXT_TAGS.include?(tag_name) && !self_closing
                close_re = /<\/#{Regexp.escape(tag_name)}\s*>/i
                if (m = close_re.match(src, pos))
                  append_text(node, src[pos...m.begin(0)], decode: false)
                  pos = m.end(0)
                else
                  append_text(node, src[pos..], decode: false)
                  pos = len
                end
              elsif !self_closing && !VOID_TAGS.include?(tag_name)
                stack.push(node)
              end
            end
          end

          root
        end

        private

        def append_text(parent, text, decode: true)
          return if text.nil? || text.empty?

          content = decode ? decode_entities(text) : text
          parent.children << Node.new(tag: nil, attrs: {}, children: [], parent: parent, text_content: content)
        end

        def find_tag_end(src, start)
          quote = nil
          i = start
          len = src.length
          while i < len
            ch = src[i]
            if quote
              quote = nil if ch == quote
            elsif ch == '"' || ch == "'"
              quote = ch
            elsif ch == ">"
              return i
            end
            i += 1
          end
          nil
        end

        def parse_open_tag(raw)
          m = raw.match(/\A([A-Za-z][A-Za-z0-9:-]*)(.*)\z/m)
          return [nil, {}] unless m

          tag = m[1].downcase
          rest = m[2]
          attrs = {}
          i = 0
          len = rest.length

          while i < len
            i += 1 while i < len && rest[i].match?(/\s/)
            break if i >= len

            name_start = i
            i += 1 while i < len && !rest[i].match?(/[\s=\/]/)
            attr_name = rest[name_start...i].downcase
            break if attr_name.empty?

            i += 1 while i < len && rest[i].match?(/\s/)
            if i < len && rest[i] == "="
              i += 1
              i += 1 while i < len && rest[i].match?(/\s/)
              if i < len && (rest[i] == '"' || rest[i] == "'")
                q = rest[i]
                i += 1
                val_start = i
                i += 1 while i < len && rest[i] != q
                attrs[attr_name] = decode_entities(rest[val_start...i])
                i += 1 if i < len && rest[i] == q
              else
                val_start = i
                i += 1 while i < len && !rest[i].match?(/\s/)
                attrs[attr_name] = decode_entities(rest[val_start...i])
              end
            else
              attrs[attr_name] = attr_name
            end
          end

          [tag, attrs]
        end
      end
    end

    # Pure-Ruby CSS selector matcher supporting tag, #id, .class, tag.class, tag#id,
    # [attr], [attr=val], [attr~=val], [attr^=val], [attr$=val], [attr*=val],
    # descendant ("A B"), child ("A > B"), and comma-separated selector lists.
    module CssSelector
      Compound = Struct.new(:tag, :id, :classes, :attrs, keyword_init: true)
      AttrCond = Struct.new(:name, :op, :value, keyword_init: true)

      class << self
        def select(roots, selector_str)
          groups = split_top_level(selector_str.to_s, ",")
          chains = groups.map { |g| parse_chain(g) }.reject(&:empty?)
          return [] if chains.empty?

          candidates = []
          Array(roots).each do |root|
            candidates << root if root.element? && root.tag != :document
            root.descendants { |n| candidates << n }
          end

          seen = {}.compare_by_identity
          matched = []
          candidates.each do |node|
            next if seen[node]
            next unless chains.any? { |chain| match_chain?(node, chain) }

            seen[node] = true
            matched << node
          end
          matched
        end

        private

        def split_top_level(str, sep)
          parts = []
          buf = +""
          bracket = 0
          quote = nil
          str.each_char do |ch|
            if quote
              buf << ch
              quote = nil if ch == quote
            elsif ch == '"' || ch == "'"
              quote = ch
              buf << ch
            elsif ch == "["
              bracket += 1
              buf << ch
            elsif ch == "]"
              bracket -= 1 if bracket > 0
              buf << ch
            elsif ch == sep && bracket == 0
              parts << buf.strip
              buf = +""
            else
              buf << ch
            end
          end
          parts << buf.strip unless buf.strip.empty?
          parts
        end

        # Returns array of [combinator, Compound] where combinator is nil (first), :descendant, or :child.
        def parse_chain(str)
          tokens = tokenize_chain(str)
          chain = []
          combinator = nil
          tokens.each do |tok|
            if tok == ">"
              combinator = :child
            elsif tok == " "
              combinator ||= :descendant
            else
              chain << [combinator, parse_compound(tok)]
              combinator = nil
            end
          end
          chain
        end

        def tokenize_chain(str)
          tokens = []
          buf = +""
          bracket = 0
          quote = nil
          i = 0
          s = str.strip
          while i < s.length
            ch = s[i]
            if quote
              buf << ch
              quote = nil if ch == quote
            elsif ch == '"' || ch == "'"
              quote = ch
              buf << ch
            elsif ch == "["
              bracket += 1
              buf << ch
            elsif ch == "]"
              bracket -= 1 if bracket > 0
              buf << ch
            elsif bracket == 0 && ch == ">"
              tokens << buf unless buf.empty?
              buf = +""
              tokens.pop if tokens.last == " "
              tokens << ">"
            elsif bracket == 0 && ch.match?(/\s/)
              unless buf.empty?
                tokens << buf
                buf = +""
              end
              tokens << " " unless tokens.empty? || tokens.last == " " || tokens.last == ">"
            else
              buf << ch
            end
            i += 1
          end
          tokens << buf unless buf.empty?
          tokens
        end

        def parse_compound(sel)
          tag = nil
          id = nil
          classes = []
          attrs = []
          i = 0
          len = sel.length

          if i < len && sel[i] == "*"
            tag = "*"
            i += 1
          elsif i < len && sel[i].match?(/[A-Za-z]/)
            start = i
            i += 1 while i < len && sel[i].match?(/[A-Za-z0-9_-]/)
            tag = sel[start...i].downcase
          end

          while i < len
            case sel[i]
            when "#"
              i += 1
              start = i
              i += 1 while i < len && sel[i].match?(/[A-Za-z0-9_:-]/)
              id = sel[start...i]
            when "."
              i += 1
              start = i
              i += 1 while i < len && sel[i].match?(/[A-Za-z0-9_-]/)
              classes << sel[start...i]
            when "["
              i += 1
              close = find_closing_bracket(sel, i)
              inner = sel[i...close].strip
              attrs << parse_attr_cond(inner)
              i = close + 1
            else
              raise ArgumentError, "invalid CSS selector syntax near #{sel[i..].inspect} in #{sel.inspect}"
            end
          end

          Compound.new(tag: tag, id: id, classes: classes, attrs: attrs)
        end

        def find_closing_bracket(str, start)
          quote = nil
          i = start
          while i < str.length
            ch = str[i]
            if quote
              quote = nil if ch == quote
            elsif ch == '"' || ch == "'"
              quote = ch
            elsif ch == "]"
              return i
            end
            i += 1
          end
          raise ArgumentError, "unterminated '[' in CSS selector: #{str.inspect}"
        end

        def parse_attr_cond(inner)
          if (m = inner.match(/\A([A-Za-z0-9_:-]+)\s*([~^$*]?=)\s*(.+)\z/))
            val = m[3].strip
            if (val.start_with?('"') && val.end_with?('"')) || (val.start_with?("'") && val.end_with?("'"))
              val = val[1...-1]
            end
            AttrCond.new(name: m[1].downcase, op: m[2], value: val)
          else
            AttrCond.new(name: inner.downcase, op: nil, value: nil)
          end
        end

        def match_chain?(node, chain, idx = chain.length - 1)
          combinator, compound = chain[idx]
          return false unless match_compound?(node, compound)
          return true if idx == 0

          if combinator == :child
            parent = node.parent
            return false unless parent && parent.element? && parent.tag != :document

            match_chain?(parent, chain, idx - 1)
          else
            anc = node.parent
            while anc && anc.element? && anc.tag != :document
              return true if match_chain?(anc, chain, idx - 1)

              anc = anc.parent
            end
            false
          end
        end

        def match_compound?(node, compound)
          return false unless node.element? && node.tag != :document
          return false if compound.tag && compound.tag != "*" && node.tag != compound.tag
          return false if compound.id && node.id != compound.id

          unless compound.classes.empty?
            node_classes = node.classes
            return false unless compound.classes.all? { |c| node_classes.include?(c) }
          end

          compound.attrs.all? { |cond| match_attr?(node, cond) }
        end

        def match_attr?(node, cond)
          return false unless node.attrs.key?(cond.name)
          return true if cond.op.nil?

          actual = node.attrs[cond.name].to_s
          case cond.op
          when "=" then actual == cond.value
          when "~=" then actual.split(/\s+/).include?(cond.value)
          when "^=" then actual.start_with?(cond.value)
          when "$=" then actual.end_with?(cond.value)
          when "*=" then actual.include?(cond.value)
          else false
          end
        end
      end
    end

    # Persistent HTTP cookie jar across integration test requests.
    class CookieJar
      Entry = Struct.new(:value, :path, keyword_init: true)

      def initialize
        @entries = {}
      end

      def [](name)
        @entries[name.to_s]&.value
      end

      def []=(name, value)
        if value.nil?
          @entries.delete(name.to_s)
        else
          @entries[name.to_s] = Entry.new(value: value.to_s, path: "/")
        end
      end

      def to_h
        @entries.transform_values(&:value)
      end

      def clear
        @entries.clear
      end

      def ingest(set_cookie_headers, request_path: "/")
        Array(set_cookie_headers).each do |raw|
          next if raw.nil? || raw.to_s.strip.empty?

          parts = raw.to_s.split(";").map(&:strip)
          pair = parts.shift
          next unless pair && pair.include?("=")

          name, value = pair.split("=", 2)
          name = name.strip
          next if name.empty?

          attrs = {}
          parts.each do |p|
            k, v = p.split("=", 2)
            attrs[k.strip.downcase] = v ? v.strip : true
          end

          expired = false
          if attrs.key?("max-age") && attrs["max-age"].to_i <= 0
            expired = true
          elsif attrs.key?("expires")
            begin
              expired = Time.httpdate(attrs["expires"]) <= AxumDsl::TestRunner.current_time
            rescue ArgumentError
              begin
                expired = Time.parse(attrs["expires"]) <= AxumDsl::TestRunner.current_time
              rescue ArgumentError
                expired = false
              end
            end
          end

          if expired || value.empty?
            @entries.delete(name)
          else
            path = attrs["path"] || default_path(request_path)
            @entries[name] = Entry.new(value: value, path: path)
          end
        end
      end

      def header_for(request_path = "/")
        req_path = request_path.to_s.split("?", 2).first
        req_path = "/" if req_path.nil? || req_path.empty?
        pairs = []
        @entries.each do |name, entry|
          next unless path_matches?(entry.path, req_path)

          pairs << "#{name}=#{entry.value}"
        end
        pairs.empty? ? nil : pairs.join("; ")
      end

      private

      def default_path(request_path)
        p = request_path.to_s.split("?", 2).first.to_s
        return "/" if p.empty? || !p.start_with?("/")

        idx = p.rindex("/")
        idx && idx > 0 ? p[0...idx] : "/"
      end

      def path_matches?(cookie_path, request_path)
        return true if cookie_path.nil? || cookie_path == "/"
        return true if request_path == cookie_path

        prefix = cookie_path.end_with?("/") ? cookie_path : "#{cookie_path}/"
        request_path.start_with?(prefix)
      end
    end

    Request = Struct.new(:method, :path, :uri, :headers, :body, :cookies, keyword_init: true)

    class Response
      attr_reader :status, :headers, :body, :set_cookies

      def initialize(status:, headers: {}, body: "", set_cookies: nil)
        @status = status.to_i
        @body = body.to_s
        @headers = {}
        @set_cookies = []

        (headers || {}).each do |k, v|
          key = k.to_s
          if key.downcase == "set-cookie"
            @set_cookies.concat(Array(v).map(&:to_s))
          end
          @headers[key.downcase] = v.is_a?(Array) ? v.join(", ") : v.to_s
        end
        @set_cookies.concat(Array(set_cookies).map(&:to_s)) if set_cookies
      end

      alias code status

      def [](name)
        @headers[name.to_s.downcase]
      end

      alias header []

      def success?
        (200..299).cover?(@status)
      end

      alias ok? success?

      def redirect?
        (300..399).cover?(@status)
      end

      def missing?
        @status == 404
      end

      alias not_found? missing?

      def location
        self["location"]
      end

      def content_type
        self["content-type"]
      end

      def json
        JSON.parse(@body)
      end
    end

    # Rails-style HTTP integration test mixin (cookie jar, request helpers, assertions).
    # Set base_url for live Net::HTTP requests OR inject a transport proc for fast in-memory tests.
    module IntegrationTest
      include TimeHelpers

      STATUS_SYMBOLS = {
        success: 200..299,
        redirect: 300..399,
        missing: 404,
        not_found: 404,
        error: 500..599,
        ok: 200,
        created: 201,
        accepted: 202,
        no_content: 204,
        moved_permanently: 301,
        found: 302,
        see_other: 303,
        not_modified: 304,
        bad_request: 400,
        unauthorized: 401,
        forbidden: 403,
        conflict: 409,
        unprocessable_entity: 422,
        unprocessable_content: 422,
        too_many_requests: 429,
        internal_server_error: 500
      }.freeze

      NET_HTTP_CLASSES = {
        "GET" => Net::HTTP::Get,
        "POST" => Net::HTTP::Post,
        "PUT" => Net::HTTP::Put,
        "PATCH" => Net::HTTP::Patch,
        "DELETE" => Net::HTTP::Delete,
        "HEAD" => Net::HTTP::Head
      }.freeze

      attr_accessor :transport
      attr_writer :base_url

      def base_url
        @base_url ||= "http://127.0.0.1:3000"
      end

      def cookie_jar
        @_cookie_jar ||= CookieJar.new
      end

      def cookies
        cookie_jar.to_h
      end

      def response
        @response
      end

      def reset_session!
        @_cookie_jar = CookieJar.new
        @response = nil
      end

      def get(path, params: nil, headers: {}, json: nil)
        request("GET", path, params: params, headers: headers, json: json)
      end

      def post(path, params: nil, headers: {}, json: nil)
        request("POST", path, params: params, headers: headers, json: json)
      end

      def put(path, params: nil, headers: {}, json: nil)
        request("PUT", path, params: params, headers: headers, json: json)
      end

      def patch(path, params: nil, headers: {}, json: nil)
        request("PATCH", path, params: params, headers: headers, json: json)
      end

      def delete(path, params: nil, headers: {}, json: nil)
        request("DELETE", path, params: params, headers: headers, json: json)
      end

      def head(path, params: nil, headers: {}, json: nil)
        request("HEAD", path, params: params, headers: headers, json: json)
      end

      def follow_redirect!(headers: {})
        raise "no response to follow redirect from" unless @response
        raise "last response (#{@response.status}) is not a redirect" unless @response.redirect? && @response.location

        loc = @response.location
        target = loc.start_with?("http://", "https://") ? URI.parse(loc).request_uri : loc
        get(target, headers: headers)
      end

      def request(method, path, params: nil, headers: {}, json: nil)
        verb = method.to_s.upcase
        req_headers = {}
        (headers || {}).each { |k, v| req_headers[k.to_s] = v.to_s }

        full_path = path.to_s
        body = nil

        if verb == "GET" || verb == "HEAD"
          if params && !params.empty?
            query = encode_form_params(params)
            sep = full_path.include?("?") ? "&" : "?"
            full_path = "#{full_path}#{sep}#{query}"
          end
        elsif !json.nil?
          body = json.is_a?(String) ? json : JSON.generate(json)
          req_headers["Content-Type"] ||= "application/json" unless header_present?(req_headers, "content-type")
          req_headers["Accept"] ||= "application/json" unless header_present?(req_headers, "accept")
        elsif params && !params.empty?
          body = encode_form_params(params)
          unless header_present?(req_headers, "content-type")
            req_headers["Content-Type"] = "application/x-www-form-urlencoded"
          end
        end

        cookie_header = cookie_jar.header_for(full_path)
        if cookie_header
          existing_key = req_headers.keys.find { |k| k.downcase == "cookie" }
          if existing_key
            req_headers[existing_key] = "#{cookie_header}; #{req_headers[existing_key]}"
          else
            req_headers["Cookie"] = cookie_header
          end
        end

        uri = URI.join(base_url.end_with?("/") ? base_url : "#{base_url}/", full_path.sub(%r{\A/+}, ""))
        req = Request.new(
          method: verb,
          path: full_path,
          uri: uri,
          headers: req_headers,
          body: body,
          cookies: cookie_jar.to_h
        )

        res = transport ? dispatch_transport(req) : dispatch_net_http(req)
        cookie_jar.ingest(res.set_cookies, request_path: full_path)
        @response = res
      end

      # --- Assertions ---

      def assert_response(expected, message = nil)
        flunk(message || "Expected a response, but no request has been made") unless @response

        actual = @response.status
        ok =
          case expected
          when Symbol
            matcher = STATUS_SYMBOLS[expected]
            raise ArgumentError, "unknown response status symbol: #{expected.inspect}" unless matcher

            matcher === actual
          when Range
            expected.cover?(actual)
          when Integer
            actual == expected
          else
            raise ArgumentError, "expected Symbol, Integer, or Range for assert_response, got #{expected.class}"
          end

        return if ok

        snippet = @response.body.to_s.strip
        snippet = "#{snippet[0, 160]}..." if snippet.length > 160
        detail = snippet.empty? ? "" : " (body: #{snippet.inspect})"
        flunk(message || "Expected response to be #{expected.inspect}, but was #{actual}#{detail}")
      end

      def assert_redirected_to(expected, message = nil)
        flunk(message || "Expected a response, but no request has been made") unless @response

        unless @response.redirect?
          flunk(message || "Expected response to be a redirect (3xx), but was #{@response.status}")
        end

        loc = @response.location
        flunk(message || "Expected redirect response to include a Location header, but none was set") if loc.nil? || loc.empty?

        matched =
          case expected
          when Regexp
            expected.match?(loc)
          when String
            loc == expected || (loc.start_with?("http://", "https://") && URI.parse(loc).request_uri == expected)
          else
            raise ArgumentError, "expected String or Regexp for assert_redirected_to, got #{expected.class}"
          end

        return if matched

        flunk(message || "Expected redirect to #{expected.inspect}, but Location was #{loc.inspect}")
      end

      def assert_select(selector, text_or_opts = UNSET, count: nil, minimum: nil, maximum: nil, html: nil, message: nil, &block)
        expected_text = UNSET
        case text_or_opts
        when Hash
          expected_text = text_or_opts.fetch(:text, UNSET)
          count = text_or_opts[:count] if text_or_opts.key?(:count)
          minimum = text_or_opts[:minimum] if text_or_opts.key?(:minimum)
          maximum = text_or_opts[:maximum] if text_or_opts.key?(:maximum)
          html = text_or_opts[:html] if text_or_opts.key?(:html)
          message = text_or_opts[:message] if text_or_opts.key?(:message)
        when false
          count = 0
        when Integer
          count = text_or_opts
        when Range
          minimum = text_or_opts.begin
          maximum = text_or_opts.end
        when String, Regexp
          expected_text = text_or_opts
        when nil
          expected_text = UNSET
        else
          expected_text = text_or_opts unless text_or_opts.equal?(UNSET)
        end

        roots =
          if html
            [HtmlParser.parse(html)]
          elsif @_select_scope
            @_select_scope
          else
            flunk(message || "Expected a response for assert_select, but no request has been made") unless @response
            [HtmlParser.parse(@response.body)]
          end

        nodes = CssSelector.select(roots, selector)

        unless expected_text.equal?(UNSET)
          nodes = nodes.select do |node|
            txt = node.normalized_text
            expected_text.is_a?(Regexp) ? expected_text.match?(txt) : txt == expected_text.to_s
          end
        end

        actual = nodes.length
        desc = expected_text.equal?(UNSET) ? selector.inspect : "#{selector.inspect} matching #{expected_text.inspect}"

        if !count.nil?
          unless actual == count
            flunk(message || "Expected exactly #{count} element(s) for #{desc}, found #{actual}")
          end
        else
          min = minimum.nil? ? 1 : minimum
          if actual < min
            flunk(message || "Expected at least #{min} element(s) for #{desc}, found #{actual}")
          end
          if !maximum.nil? && actual > maximum
            flunk(message || "Expected at most #{maximum} element(s) for #{desc}, found #{actual}")
          end
        end

        if block
          previous = @_select_scope
          @_select_scope = nodes
          begin
            block.call(nodes)
          ensure
            @_select_scope = previous
          end
        end

        nodes
      end

      def assert_difference(expression, difference = 1, message = nil)
        exprs = Array(expression)
        before = exprs.map(&:call)
        result = yield
        after = exprs.map(&:call)

        exprs.each_index do |i|
          expected = before[i] + difference
          next if after[i] == expected

          flunk(message || "Expected value to change by #{difference} (from #{before[i].inspect} to #{expected.inspect}), but got #{after[i].inspect}")
        end
        result
      end

      def assert_no_difference(expression, message = nil, &block)
        assert_difference(expression, 0, message || "Expected value not to change", &block)
      end

      def assert_changes(expression, message = nil, from: UNSET, to: UNSET)
        before = expression.call
        unless from.equal?(UNSET) || matches_expected?(from, before)
          flunk(message || "Expected initial value to match #{from.inspect}, but was #{before.inspect}")
        end

        result = yield
        after = expression.call

        if after == before
          flunk(message || "Expected value to change from #{before.inspect}, but it did not change")
        end

        unless to.equal?(UNSET) || matches_expected?(to, after)
          flunk(message || "Expected value to change to #{to.inspect}, but changed from #{before.inspect} to #{after.inspect}")
        end

        result
      end

      def assert_no_changes(expression, message = nil, from: UNSET)
        before = expression.call
        unless from.equal?(UNSET) || matches_expected?(from, before)
          flunk(message || "Expected initial value to match #{from.inspect}, but was #{before.inspect}")
        end

        result = yield
        after = expression.call

        unless after == before
          flunk(message || "Expected value not to change from #{before.inspect}, but changed to #{after.inspect}")
        end

        result
      end

      private

      def matches_expected?(expected, actual)
        case expected
        when Regexp
          expected.match?(actual.to_s)
        when Range, Module
          expected === actual
        else
          actual == expected
        end
      end

      def header_present?(headers, lower_name)
        headers.keys.any? { |k| k.downcase == lower_name }
      end

      def encode_form_params(params)
        pairs = flatten_params(params)
        URI.encode_www_form(pairs)
      end

      def flatten_params(obj, prefix = nil, out = [])
        case obj
        when Hash
          obj.each do |k, v|
            key = prefix ? "#{prefix}[#{k}]" : k.to_s
            flatten_params(v, key, out)
          end
        when Array
          obj.each do |v|
            key = "#{prefix}[]"
            flatten_params(v, key, out)
          end
        else
          out << [prefix.to_s, obj.nil? ? "" : obj.to_s]
        end
        out
      end

      def dispatch_transport(req)
        raw = transport.call(req)
        case raw
        when Response
          raw
        when Hash
          Response.new(
            status: raw[:status] || raw["status"] || 200,
            headers: raw[:headers] || raw["headers"] || {},
            body: raw[:body] || raw["body"] || "",
            set_cookies: raw[:set_cookies] || raw["set_cookies"]
          )
        when Array
          status, hdrs, body = raw
          body_str = body.respond_to?(:each) && !body.is_a?(String) ? body.to_a.join : body.to_s
          Response.new(status: status, headers: hdrs || {}, body: body_str)
        else
          raise ArgumentError, "transport must return Response, Hash, or [status, headers, body]"
        end
      end

      def dispatch_net_http(req)
        klass = NET_HTTP_CLASSES.fetch(req.method) { raise ArgumentError, "unsupported HTTP method: #{req.method}" }
        net_req = klass.new(req.uri.request_uri)
        req.headers.each { |k, v| net_req[k] = v }
        net_req.body = req.body if req.body && net_req.request_body_permitted?

        net_res = Net::HTTP.start(req.uri.host, req.uri.port, use_ssl: req.uri.scheme == "https") do |http|
          http.request(net_req)
        end

        hdrs = {}
        net_res.each_header { |k, v| hdrs[k] = v }
        Response.new(
          status: net_res.code.to_i,
          headers: hdrs,
          body: net_res.body.to_s,
          set_cookies: net_res.get_fields("set-cookie")
        )
      end
    end
  end
end
