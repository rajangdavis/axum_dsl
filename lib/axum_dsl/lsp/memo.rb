# frozen_string_literal: true

module AxumDsl
  module Lsp
    # The language server's incremental state (R2rCore::Incr): each file's text is an input and its Prism parse is a
    # query on it, so a compile from the root re-parses only the files whose text changed since the last compile.
    # `Memo.parse` is what the reader calls for every file it parses; with no database installed (`check`, `build`,
    # the first compile of a process that never calls `enable`) it is exactly Prism.parse.
    #
    # Not modeled yet, so recomputed by every compile: lowering (declarations, routes, bodies, views, bindings), the
    # type collector and the graph. They read across files through one Reader, and the whole-program compile stays
    # the fallback for all of it.
    module Memo
      @db = nil

      class << self
        attr_reader :db

        def enable = (@db ||= R2rCore::Incr::Db.new)

        def disable = (@db = nil)

        def enabled? = !@db.nil?

        # Prism's result for `text`, the content of the file at `path` (nil: read from disk). An equal text reuses the parse (its nodes and
        # source object); the caller registers the path of that source (AxumDsl.register_source) on each compile.
        def parse(path, text)
          return(text ? Prism.parse(text) : Prism.parse_file(path)) unless @db

          key = AxumDsl.canon(path)
          @db.set_input([:text, key], text || File.read(path, encoding: "UTF-8"))
          @db.query([:parse, key]) { Prism.parse(@db.input([:text, key])) }
        end
      end
    end
  end
end
