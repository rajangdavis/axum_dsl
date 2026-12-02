# frozen_string_literal: true

module AxumDsl
  module Db
    # Whether a statement can violate a UNIQUE or PRIMARY KEY constraint, which the generated crate reports as
    # AppError::RecordNotUnique. Only an INSERT or an UPDATE can; a SELECT or a DELETE cannot. The migrations
    # say which columns are unique (CREATE UNIQUE INDEX, a UNIQUE or PRIMARY KEY column or table constraint). When
    # the service declares none, or the statement's table is not in them, every INSERT and UPDATE is assumed to
    # (the conservative answer: a rescue written for it is dead code at worst).
    module Unique
      INSERT = /\A\s*(?:INSERT|REPLACE)\b(?:\s+(?:OR\s+)?(IGNORE|REPLACE|ABORT|FAIL|ROLLBACK))?\s+INTO\s+["`\[]?(\w+)["`\]]?\s*(?:\(([^)]*)\))?/im
      UPDATE = /\A\s*UPDATE\b(?:\s+OR\s+\w+)?\s+["`\[]?(\w+)["`\]]?\s+SET\s+(.*?)(?:\bWHERE\b|\bRETURNING\b|\z)/im
      INDEX = /CREATE\s+UNIQUE\s+INDEX\b[^(]*?\bON\s+["`\[]?(\w+)["`\]]?\s*\(([^)]*)\)/im
      TABLE = /CREATE\s+TABLE\b(?:\s+IF\s+NOT\s+EXISTS)?\s+["`\[]?(\w+)["`\]]?\s*\(/im

      module_function

      # Whether the declared statement `q` (the IR entry of a `query` or `execute`) can raise RecordNotUnique.
      def risk?(q, migration_sql)
        schema = migration_sql ? tables(migration_sql) : nil
        (q["sqls"] || [q["sql"].to_s]).any? { |sql| statement?(sql, schema) }
      end

      def statement?(sql, schema)
        if (m = sql.match(INSERT))
          return false if %w[IGNORE REPLACE].include?(m[1].to_s.upcase) || sql.match?(/\bON\s+CONFLICT\b/i) || sql.match?(/\bON\s+DUPLICATE\s+KEY\b/i) || sql.lstrip.match?(/\AREPLACE\b/i)

          known = schema&.fetch(m[2].downcase, nil)
          return true if known.nil?

          known[:any] || m[3].to_s.split(",").any? { |c| names(c).first == "id" }
        elsif (m = sql.match(UPDATE))
          known = schema&.fetch(m[1].downcase, nil)
          return true if known.nil?

          set = m[2].split(/,(?![^(]*\))/).map { |part| names(part.split("=", 2).first).first }.compact
          set.any? { |c| known[:columns].include?(c) }
        else
          false
        end
      end

      def names(text) = text.to_s.scan(/[A-Za-z_]\w*/).map(&:downcase)

      # table => { columns: [every column in a unique index or constraint], any: whether there is one beyond the rowid }.
      def tables(sql)
        found = Hash.new { |h, t| h[t] = { columns: [], any: false } }
        sql.scan(INDEX) do |table, cols|
          entry = found[table.downcase]
          entry[:columns].concat(names(cols))
          entry[:any] = true
        end
        sql.to_enum(:scan, TABLE).each do
          match = Regexp.last_match
          table = match[1].downcase
          entry = found[table]
          body_of(sql, match.end(0)).each do |part|
            words = names(part)
            if words.first == "unique" || (words.first == "primary" && words[1] == "key") || (words.first == "constraint" && words.include?("unique"))
              cols = part[/\((.*)\)/m, 1]
              entry[:columns].concat(names(cols))
              entry[:any] = true unless words.first == "primary" && names(cols).size == 1
            elsif words.first == "constraint" || words.first == "foreign" || words.first == "check" || words.first == "key" || words.first == "index"
              next
            elsif words.include?("unique") || (words.include?("primary") && words.include?("key"))
              entry[:columns] << words.first
              entry[:any] = true unless words.include?("primary") && part.match?(/\b(?:INTEGER|AUTO_INCREMENT)\b/i)
            end
          end
        end
        found
      end

      # The comma-separated definitions of a CREATE TABLE whose "(" ends at `from`.
      def body_of(sql, from)
        depth = 1
        parts = [+""]
        sql[from..].each_char do |ch|
          depth += 1 if ch == "("
          depth -= 1 if ch == ")"
          break if depth.zero?

          ch == "," && depth == 1 ? parts << +"" : parts.last << ch
        end
        parts
      end
    end
  end
end
