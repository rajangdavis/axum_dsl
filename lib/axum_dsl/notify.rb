# frozen_string_literal: true

module AxumDsl
  # Warnings (behaviour differs from what the source suggests) and notices
  # (informational). They never change generated code and never fail the build;
  # the environment only decides what is PRINTED. SPEC.md sections 9.3 and 9.4.
  #
  #   AXUM_DSL_WARN=all|none|CODE,CODE      (default all)
  #   AXUM_DSL_NOTICE=all|none|CODE,CODE    (default all)
  module Notify
    # `short`: what an editor shows in place of a `message` that lists SQL (nil: the message itself). `check` prints the message.
    Note = Struct.new(:code, :level, :path, :line, :col, :message, :short)

    CODES = { "N-STR-STRIP-RUBY" => :notice, "N-STR-STRIP-RUST" => :notice,
              "W-BINDING-UNLOADED" => :warning,
              "W-STR-CAPITALIZE" => :warning,
              "N-RUST-INJECTED" => :notice,
              "W-RUST-FN-MISSING" => :warning,
              "N-FILE-UNCHECKED" => :notice,
              "W-FILE-ARGS-UNCHECKED" => :warning,
              "N-EXEC-INJECTED" => :notice,
              "N-BINDING" => :notice,
              "N-OPENAPI" => :notice,
              "N-DEPRECATED-FEATURE" => :notice,
              "N-VIEW-LOCALS" => :notice,
              "N-DESTROY" => :notice,
              "N-ATTACHED" => :notice,
              "N-CALLBACKS" => :notice,
              "N-PATH-PARAM-DERIVED" => :notice,
              "N-RESCUE" => :notice }.freeze
    # Notices that print only when asked for by name (AXUM_DSL_NOTICE=N-RESCUE, or `all` written out): one per route,
    # so they would bury the others in a service of any size. Unset, the gate is "all but these".
    QUIET = %w[N-RESCUE].freeze
    GATES = { warning: "AXUM_DSL_WARN", notice: "AXUM_DSL_NOTICE" }.freeze

    @notes = []

    class << self
      attr_reader :notes

      def reset! = @notes = []

      # The notes the gates allow, for callers that print them their own way (check --format json).
      def visible(env = ENV)
        GATES.each_value { |var| validate(var, env) }
        @notes.select { |note| shown?(note, env) }
      end

      def add(path, node, code, message, short: nil)
        loc = node.location
        @notes << Note.new(code, CODES.fetch(code), AxumDsl.file_of(node) || path, loc.start_line, loc.start_column + 1, message, short)
      end

      # Prints what the gates allow and counts the rest. Returns the hidden notes.
      # An unknown code in a gate is an error, so a typo cannot silently hide nothing.
      def report(io = $stderr, env = ENV)
        GATES.each_value { |var| validate(var, env) }
        hidden = []
        @notes.each do |note|
          if shown?(note, env)
            io.puts "#{note.path}:#{note.line}:#{note.col}: #{note.level} #{note.code}: #{note.message}"
          else
            hidden << note
          end
        end
        unless hidden.empty?
          tally = hidden.group_by(&:code).map { |code, ns| "#{code} x#{ns.size}" }.join(", ")
          io.puts "#{hidden.size} notification(s) hidden (#{tally})"
        end
        hidden
      end

      private

      def setting(var, env) = env.fetch(var, "all").strip

      def validate(var, env)
        value = setting(var, env)
        return if %w[all none].include?(value)

        unknown = value.split(",").map(&:strip) - CODES.keys
        raise CompileError, "#{var}: unknown code(s) #{unknown.join(', ')}" unless unknown.empty?
      end

      def shown?(note, env)
        var = GATES.fetch(note.level)
        return !QUIET.include?(note.code) unless env.key?(var)

        value = setting(var, env)
        return true if value == "all"
        return false if value == "none"

        value.split(",").map(&:strip).include?(note.code)
      end
    end
  end
end
