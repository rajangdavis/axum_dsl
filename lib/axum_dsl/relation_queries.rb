# frozen_string_literal: true

module AxumDsl
  # The reader's side of a `query` or `execute` (docs/database.md): the one place a statement becomes an entry of
  # srv["queries"], whichever way it is written. Written with `sql:` the entry is made at once. Written as a
  # relation (a block inside a `model` that names its table, read by Db::Chain) the entry is made in the same
  # place, in declaration order, with "sql" nil, and `check_relation_queries` fills the SQL in once every table,
  # model, scope and record is known; nothing downstream sees a difference (the entry has the same keys).
  module RelationQueries
    private

    # The tail every statement shares: the spelling is checked (exactly one of `sql:` and a block), the SQL
    # text's placeholders against `args:` (a relation's are checked when it is rendered), and the entry is pushed.
    # `relation` is the block node, or nil for `sql:`.
    def add_statement(srv, node, name, what, args, returns, sql, relation)
      if sql.nil? == relation.nil?
        both = sql ? "has both `sql:` and a block; write one" : "has neither `sql:` nor a block; write one"
        bad(node, "#{what} `#{name}` #{both}: `#{what} :#{name}, args: {...}, sql: \"SELECT ...\"` or " \
                  "`#{what} :#{name}, args: {...} do where(...) end` (a relation, inside a `model` that names its `table:`)")
      end
      if relation
        check_relation_block(node, what, name, relation)
      else
        bad(node, "`sql:` is empty") if sql.strip.empty?
        check_placeholders(node, what, name, sql, args)
      end
      entry = { "name" => name, "kind" => what, "args" => args.to_a, "sql" => sql,
                "at" => "#{AxumDsl.file_of(node) || @path}:#{node.location.start_line}", **located(node) }
      if what == "query"
        entry["returns"] = returns
      else
        entry["shape"] = "execute"
        entry["rtype"] = "i64"
      end
      srv["queries"] << entry
      (@query_nodes ||= {})[name] = node
      (@flags["queries"] ||= {})[name] = entry
      # `records_at` is how many records are declared by this spot, where a record this relation derives is placed.
      (@relation_queries ||= {})[name] = { node: node, model: @declaring_model, body: relation.body, entry: entry,
                                           records_at: srv["records"].size } if relation
    end

    def check_relation_block(node, what, name, relation)
      model = @declaring_model
      unless model
        bad(node, "#{what} `#{name}` is written as a relation, which belongs in a `model :Name, table: :a_declared_table do ... end`; " \
                  "at the top level give it `sql:`")
      end
      if @models[model]["table"].nil? && !@models[model]["inherits_from"]
        bad(node, "#{what} `#{name}` is a relation, so model \"#{model}\" names its table: `model :#{model}, table: :a_declared_table`; or give the statement `sql:`")
      end
      bad(relation.parameters, "the block of #{what} `#{name}` takes no parameters") if relation.parameters
      bad(relation, "#{what} `#{name}` has an empty block; write the relation, such as `where(id: arg(:id))`") if relation.body.nil?
    end

    # The `:name` placeholders of SQL text against `args:`: `?`, `$name` and `@name` are refused, every `:name`
    # must be declared, every declared argument must be used.
    def check_placeholders(node, what, name, sql, args)
      named = []
      Db::Sql.placeholders(sql).each do |ph|
        case ph.kind
        when :named then named << ph.name
        when :anonymous, :numbered
          bad(node, "#{what} `#{name}` uses a `?` placeholder; write `:name` and declare it in `args:` (SQLite binds `:name` natively, so the SQL stays as written)")
        else
          sigil = ph.kind == :dollar ? "$" : "@"
          bad(node, "#{what} `#{name}` uses `#{sigil}#{ph.name}`; write `:#{ph.name}` instead: `:name` is the placeholder syntax here")
        end
      end
      named.uniq!
      if (missing = (named - args.keys).first)
        declared = args.empty? ? "" : " (declared: #{args.keys.join(', ')})"
        bad(node, "#{what} `#{name}`: the SQL uses `:#{missing}` but `args:` does not declare it#{declared}", word: missing, from: args.keys)
      end
      return unless (extra = (args.keys - named).first)

      bad(node, "#{what} `#{name}`: `args:` declares `#{extra}` but the SQL has no `:#{extra}` placeholder")
    end

    # Once every table, model, scope and record is read (after check_models, before check_queries): each relation
    # statement is read into Db::Rel, rendered, matched with its record and given its SQL, in place, so the entries
    # keep the order they were declared in.
    def check_relation_queries(srv)
      return unless @relation_queries

      schema = Db::Schema.from_ir(srv["tables"])
      models = Db::Models.from_ir(srv["models"], srv["exprs"], schema)
      @relation_queries.each do |name, rq|
        entry = rq[:entry]
        rq[:infer]&.each do |param, column| # a class predicate's parameter has the type of the column it is compared with
          col = schema.column(models.table(rq[:model]), column) or next
          bad(rq[:node], "class predicate parameter `#{param}` is compared with `#{column}`, a :#{col[:type]} column, and a predicate takes #{Db::SCALARS.map { |t| ":#{t}" }.join(", ")}") unless Db::SCALARS.include?(col[:type])
          entry["args"] = entry["args"].map { |n, t| n == param ? [n, col[:type]] : [n, t] }
        end
        args = entry["args"].to_h
        label = "#{entry['kind']} `#{name}`"
        chain = Db::Chain.new(model: rq[:model], models: models, schema: schema, args: args, label: label,
                              kind: entry["kind"], bad: method(:bad),
                              locals: (rq[:locals] || []).to_h { |p| [p, Db::Rel::Arg.new(p)] })
        out = chain.call(rq[:body], entry["returns"])
        resolve_relation_record(srv, rq, label, entry["returns"], out[:returns], out[:sources])
        mark_enum_fields(srv, rq, entry["returns"], out[:columns], models)
        entry["enum_args"] = out[:enum_args] if out[:enum_args] # an enum symbol at the call site, lowered by body.rb query_call
        (out[:sqls] || [out[:sql]]).each { |sql| check_placeholders(rq[:node], entry["kind"], name, sql, args) }
        entry["sql"] = out[:sql]
        entry["current_defaults"] = out[:current_defaults] if out[:current_defaults] # `belongs_to default:`, filled at the call by body.rb query_call
        if out[:hashed_args] # has_secure_password: these args are hashed before they are bound (db/sqlite.rb, body.rb query_call)
          entry["hashed_args"] = out[:hashed_args]
          entry["validate_password"] = out[:validate_password] if out[:validate_password] # the attribute, for the message
        end
        next unless out[:sqls]

        entry["sqls"] = out[:sqls]
        announce_destroy(rq, label, out[:sqls])
      end
    end

    # --- Rails finders (docs/database.md, "Finders") ---------------------------------------------------------------

    FINDERS = %i[find find_by find_by!].freeze

    # The statement `Room.find(id)`, `Room.find_by(id: x)` and `Room.find_by!(id: x)` all stand for: `room_find_by_id`.
    def self.finder_statement(model, columns)
      "#{model.gsub("::", "_").gsub(/([a-z\d])([A-Z])/, "\\1_\\2").downcase}_find_by_#{columns.join("_and_")}"
    end

    # The columns a finder call asks about: `find` takes the id, `find_by` keyword arguments (one per column); nil when the call is
    # not written that way.
    def self.finder_columns(call)
      args = call.arguments&.arguments.to_a
      return nil if call.block
      return (args.size == 1 && !args[0].is_a?(Prism::KeywordHashNode) && !args[0].is_a?(Prism::SplatNode) ? ["id"] : nil) if call.name == :find

      pairs = args.size == 1 && args[0].is_a?(Prism::KeywordHashNode) ? args[0].elements : []
      pairs.empty? || !pairs.all? { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) } ? nil : pairs.map { |e| e.key.unescaped }
    end

    # Once every model is read, before the relations are rendered: each `Model.find(id)` / `Model.find_by(col: v)` / `Model.find_by!(col: v)` in
    # any file read becomes a relation statement of that model, `where(col: arg(:col))` answering the first row (`:Model?`), made as if
    # written in the model and dropped when no body calls it. The call itself is lowered by body.rb (`find` and `find_by!` raise RecordNotFound
    # on nil, as `name!(...)` does).
    def add_finder_statements(srv)
      return unless @models && @source_programs

      @source_programs.each do |program|
        walk_nodes(program) do |n|
          next unless n.is_a?(Prism::CallNode) && FINDERS.include?(n.name) && (n.receiver.is_a?(Prism::ConstantReadNode) || n.receiver.is_a?(Prism::ConstantPathNode))

          model = @models[n.receiver.slice] or next
          add_finder_statement(srv, n, model)
        end
      end
    end

    def add_finder_statement(srv, call, model)
      mname = model["name"]
      who = "#{mname}.#{call.name}"
      shape = call.name == :find ? "`#{who}(id)`" : "`#{who}(column: value, ...)`"
      columns = RelationQueries.finder_columns(call) or
        bad(call, call.name == :find ? "`#{who}` takes one argument, the id: #{shape}" : "`#{who}` takes keyword arguments, one per column: #{shape}")
      sname = RelationQueries.finder_statement(mname, columns)
      return if @flags.dig("finders", sname)

      bad(call, "`#{who}` makes the statement `#{sname}`, which is already declared#{first_at(call, @query_nodes[sname])}; call that one") if @flags.dig("queries", sname)
      bad(call, "model \"#{mname}\" names no table, so `#{who}` has nothing to read: `model :#{mname}, table: :a_declared_table`") if model["table"].nil? && !model["inherits_from"]
      schema = (@finder_schema ||= Db::Schema.from_ir(srv["tables"]))
      table = Db::Models.from_ir(srv["models"], srv["exprs"], schema).table(mname)
      args = columns.to_h do |c|
        col = schema.column(table, c)
        have = schema.columns(table).map { |x| x[:name] }
        bad(call, "`#{who}`: table `#{table}` has no column `#{c}` (columns: #{have.join(", ")})", word: c, from: have) unless col
        bad(call, "`#{who}`: `#{c}` is a :#{col[:type]} column, and a finder takes #{Db::SCALARS.map { |t| ":#{t}" }.join(", ")}") unless Db::SCALARS.include?(col[:type])
        [c, col[:type].to_s]
      end
      at = "#{AxumDsl.file_of(call) || @path}:#{call.location.start_line}"
      entry = { "name" => sname, "kind" => "query", "args" => args.to_a, "sql" => nil, "at" => at, **located(call),
                "returns" => { "shape" => "one", "record" => mname.delete(":") }, "derived" => { "from" => "`#{who}`", "at" => at } }
      srv["queries"] << entry
      (@query_nodes ||= {})[sname] = call
      (@flags["queries"] ||= {})[sname] = entry
      (@flags["finders"] ||= {})[sname] = true
      source = "where(#{columns.map { |c| "#{c}: arg(:#{c})" }.join(", ")})"
      (@relation_queries ||= {})[sname] = { node: call, model: mname, body: Prism.parse(source).value.statements, entry: entry, records_at: srv["records"].size }
    end

    # --- has_one_attached (docs/database.md, "Attachments") ---------------------------------------------------------------

    ATTACHMENT_TABLE = "active_storage_attachments"
    VARIANT_TABLE = "active_storage_variant_records"
    BLOB_TABLE = "active_storage_blobs"
    ATTACHED_COLUMNS = { ATTACHMENT_TABLE => %w[name record_type record_id blob_id],
                         BLOB_TABLE => %w[key filename content_type metadata service_name byte_size checksum] }.freeze

    # The models that own Active Storage's tables, [attachment model, blob model]: a `has_one_attached` reads and writes
    # through them, whatever they are named.
    def attached_models(node, who)
      [ATTACHMENT_TABLE, BLOB_TABLE].map do |table|
        owners = @models.values.select { |m| m["table"] == table }.map { |m| m["name"] }
        bad(node, "#{who} needs a model that owns the table `#{table}`: `model :#{table == ATTACHMENT_TABLE ? 'Attachment' : 'Blob'}, table: :#{table}`") if owners.empty?
        bad(node, "#{who}: the table `#{table}` is owned by several models (#{owners.join(', ')}), so no one model reads it") if owners.size > 1
        owners.first
      end
    end

    # The derived `:<name>_attachment` association names the attachment model (check_models, before the registry is built).
    def resolve_attached(models)
      models.each_value do |m|
        (m["attached"] || []).each do |a|
          node = @attached_nodes.fetch([m["name"], a["name"]])
          attachment, = attached_models(node, "model \"#{m['name']}\" has_one_attached :#{a['name']}")
          m["associations"].find { |x| x["name"] == "#{a['name']}_attachment" }["model"] = attachment
        end
      end
    end

    # The statements `attach(:name, owner_id, stored)` runs, made as if written in the models that own their tables: the blob
    # row, the old attachment removed, the attachment row and the owner touched. They are ordinary relation statements, rendered
    # by check_relation_queries, each carrying where it came from ("derived"), and `attach` (body.rb) is the one call that runs
    # them, in this order. @flags["attached"] tells it their names.
    def check_attached(srv)
      @models&.each_value do |m|
        (m["attached"] || []).each { |a| add_attached_statements(srv, m, a) }
      end
    end

    def add_attached_statements(srv, model, attached)
      name = attached["name"]
      node = @attached_nodes.fetch([model["name"], name])
      who = "model \"#{model['name']}\" has_one_attached :#{name}"
      attachment_model, blob_model = attached_models(node, who)
      schema = Db::Schema.from_ir(srv["tables"])
      ATTACHED_COLUMNS.each do |table, columns|
        have = schema.columns(table).map { |c| c[:name] }
        missing = columns - have
        bad(node, "#{who}: table `#{table}` has no column `#{missing.first}` (columns: #{have.join(', ')})", word: missing.first, from: have) unless missing.empty?
      end
      other = (@flags["attached"] || {})[name]
      bad(node, "#{who}: model \"#{other['model']}\" declares `has_one_attached :#{name}` too, and `attach(:#{name}, ...)` names the attachment alone; give them different names") if other
      snake = model["name"].split("::").last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      stem = "#{snake}_#{name}"
      owner = "#{snake}_id"
      owner_args = { owner => "i64" }
      specs = [
        ["insert", "insert_#{stem}_blob", blob_model,
         { "key" => "string", "filename" => "string", "content_type" => "string", "metadata" => "string", "byte_size" => "i64", "checksum" => "string" },
         'insert!(key: arg(:key), filename: arg(:filename), content_type: arg(:content_type), metadata: arg(:metadata), service_name: "local", byte_size: arg(:byte_size), checksum: arg(:checksum))'],
        ["detach", "detach_#{stem}", attachment_model, owner_args,
         "where(record_type: \"#{model['name']}\", record_id: arg(:#{owner}), name: \"#{name}\").delete_all"],
        ["attach", "attach_#{stem}", attachment_model, owner_args.merge("key" => "string"),
         "insert_from(#{blob_model}.where(key: arg(:key)), name: \"#{name}\", record_type: \"#{model['name']}\", record_id: arg(:#{owner}), blob_id: :id)"]
      ]
      if schema.columns(model["table"]).any? { |c| c[:name] == "updated_at" }
        specs << ["touch", "touch_#{stem}", model["name"], owner_args, "where(id: arg(:#{owner})).touch_all"]
      end
      # `purge(:name, owner_id)` runs these (and the touch and the detach above): the variants of the owner's blob (their image
      # attachments, records and blobs), then the blob. Each finds the blob through the owner's attachment row, so they run before the detach.
      variant_model = @models.values.find { |m| m["table"] == VARIANT_TABLE }&.fetch("name")
      mine = "#{attachment_model}.where(record_type: \"#{model['name']}\", record_id: arg(:#{owner}), name: \"#{name}\").select(:blob_id)"
      images = "record_type: \"ActiveStorage::VariantRecord\", record_id: #{variant_model}.where(blob_id: #{mine}).select(:id)"
      # SQLite enforces the foreign keys of the Active Storage tables, so a child goes before its parent: the blob ids are read first
      # (the attachments that name them are about to go), then the variant images, the variant records, the variant blobs, the
      # attachment and last the blob, each blob by the ids read.
      ids_arg = { "ids" => "string" }
      ids_of = "pick(coalesce(group_concat(:blob_id), \"\"))"
      own_ids = "where(record_type: \"#{model['name']}\", record_id: arg(:#{owner}), name: \"#{name}\").#{ids_of}"
      if variant_model
        specs << ["purge_read_variant_blob_ids", "purge_#{stem}_variant_blob_ids", attachment_model, owner_args, "where(#{images}).#{ids_of}"]
        specs << ["purge_read_blob_ids", "purge_#{stem}_blob_ids", attachment_model, owner_args, own_ids]
        specs << ["purge_variant_images", "purge_#{stem}_variant_images", attachment_model, owner_args, "where(#{images}).delete_all"]
        specs << ["purge_variants", "purge_#{stem}_variants", variant_model, owner_args, "where(blob_id: #{mine}).delete_all"]
        specs << ["purge_variant_blobs", "purge_#{stem}_variant_blobs", blob_model, ids_arg, "where(id: in_ids(arg(:ids))).delete_all"]
      else
        specs << ["purge_read_blob_ids", "purge_#{stem}_blob_ids", attachment_model, owner_args, own_ids]
      end
      specs << ["purge_blob", "purge_#{stem}_blob", blob_model, ids_arg, "where(id: in_ids(arg(:ids))).delete_all"]
      derived = { "from" => attached["from"], "at" => attached["at"] }
      statements = {}
      purge = {}
      specs.each do |role, sname, owner_model, args, source|
        bad(node, "#{who} makes the statement `#{sname}`, which is already declared; remove that one (`attach(:#{name}, ...)` runs the generated statement)") if @flags.dig("queries", sname)
        entry = { "name" => sname, "kind" => "execute", "args" => args.to_a, "sql" => nil,
                  "at" => "#{AxumDsl.file_of(node) || @path}:#{node.location.start_line}", **located(node),
                  "shape" => "execute", "rtype" => "i64", "derived" => derived }
        # The blob ids a purge reads: a query answering a string (check_queries gives it its shape and type).
        entry = entry.except("shape", "rtype").merge("kind" => "query", "returns" => { "shape" => "scalar", "type" => "string", "nilable" => false }) if role.start_with?("purge_read_")
        srv["queries"] << entry
        (@query_nodes ||= {})[sname] = node
        (@flags["queries"] ||= {})[sname] = entry
        (@relation_queries ||= {})[sname] = { node: node, model: owner_model, body: Prism.parse(source).value.statements, entry: entry,
                                              records_at: srv["records"].size }
        (role.start_with?("purge_") ? purge : statements)[role] = sname
        graph_attached_statement(model["name"], name, sname, role, derived)
      end
      purge_run = [statements["touch"], *purge.values_at("purge_read_variant_blob_ids", "purge_read_blob_ids", "purge_variant_images", "purge_variants", "purge_variant_blobs"),
                   statements["detach"], purge["purge_blob"]].compact
      (@flags["attached"] ||= {})[name] = { "model" => model["name"], "owner_arg" => owner, "statements" => statements, "purge" => purge,
                                           # `purge` runs these, the owner touched first; `attach(..., replace: :purge)` the same without the touch, before the blob row
                                           "purge_run" => purge_run, "replace_run" => purge_run - [statements["touch"]],
                                           # the statements that take the blob ids a read answered: name => that read's name
                                           "ids_from" => { purge["purge_variant_blobs"] => purge["purge_read_variant_blob_ids"], purge["purge_blob"] => purge["purge_read_blob_ids"] }.compact,
                                           **derived }
    end

    # The notice lists the statements with their SQL in the order `attach` runs them, so none of it is hidden.
    def announce_attached(_srv)
      (@flags["attached"] || {}).each do |name, info|
        list = info["statements"].values.each_with_index.map { |sname, i| "#{i + 1}. #{sname}: #{@flags['queries'].fetch(sname)['sql']}" }.join("; ")
        Notify.add(@path, @attached_nodes.fetch([info["model"], name]), "N-ATTACHED",
                   "#{info['from']} of model \"#{info['model']}\" derives the associations `#{name}_attachment` and `#{name}_blob`, " \
                   "the condition `attached(:#{name})` and the statements `attach(:#{name}, #{info['owner_arg']}, stored)` runs in this order " \
                   "inside a `transaction` (`fresh: true` leaves out the detach and the touch; `replace: :purge` runs the purge statements below, without the touch, in place of the detach): #{list}. " \
                   "`purge(:#{name}, #{info['owner_arg']})` runs these in this order inside a `transaction` (the files stay on disk): #{info["purge_run"].each_with_index.map { |sname, i| "#{i + 1}. #{sname}: #{@flags['queries'].fetch(sname)['sql']}" }.join("; ")}",
                   short: "#{info['from']} derives `#{name}_attachment`, `#{name}_blob`, `attached(:#{name})`, `attach` (#{info['statements'].size} statements) " \
                          "and `purge` (#{info['purge_run'].size} statements); `axum_dsl check` prints their SQL")
      end
    end
    # A destroy runs several statements as one unit (the call site must be a `transaction`); the notice lists them in
    # the order they run, so the deletes the `dependent:` declarations imply are not hidden.
    def announce_destroy(rq, label, sqls)
      list = sqls.each_with_index.map { |sql, i| "#{i + 1}. #{sql}" }.join("; ")
      Notify.add(@path, rq[:node], "N-DESTROY",
                 "#{label} destroys the row and what depends on it with #{sqls.size} statements, run in this order as one unit " \
                 "inside a `transaction`: #{list}",
                 short: "#{label} destroys the row and what depends on it with #{sqls.size} statements in one `transaction`; `axum_dsl check` prints them")
    end

    # --- after_create / after_create_commit / after_update_commit / after_destroy_commit / after_save_commit (docs/database.md, "Callbacks") ---------------------------------------------------------------

    # Once every statement is read (after check_relation_queries): each callback of a model is a statement, run after every `insert!`
    # relation of that model. How each argument of the callback is bound is decided here, by name, and refused when it is ambiguous:
    #   ["create", name]  an argument of the insert of the same name
    #   ["id"]            `id` or `<model>_id`: the id the insert returns (`returning: :id`), so its call is assigned to a local
    #   ["extra", name]   otherwise a keyword on the call of the insert, `create_message(..., body: indexed)`
    # @flags["callbacks"][insert statement] = [{ "name", "kind", "args" => { argument => binding } }], read by body.rb (transaction_expr).
    def check_callbacks(_srv)
      (@models || {}).each_value do |m|
        callbacks = m["callbacks"] or next
        sites = (@relation_queries || {}).select { |_n, rq| rq[:model] == m["name"] && !rq[:entry]["derived"] && callback_event(rq) }
        callbacks.each do |c|
          node = @callback_nodes.fetch([m["name"], c["name"]])
          events = CALLBACK_EVENTS.fetch(c["kind"])
          bad(node, "model \"#{m["name"]}\" declares `#{c["kind"]} :#{c["name"]}`, but has no #{events.map { |e| CALLBACK_RELATIONS.fetch(e) }.join(" or ")} relation for it to follow; " \
                    "declare one: #{CALLBACK_EXAMPLES.fetch(events[0]).sub("MODEL", snake_name(m["name"]))}") unless sites.any? { |_n, rq| events.include?(callback_event(rq)) }
          bad(node, "model \"#{m["name"]}\" `#{c["kind"]} :#{c["name"]}`: no statement `#{c["name"]}`", word: c["name"], from: @flags["queries"].keys) unless @flags.dig("queries", c["name"])
        end
        sites.each do |cname, rq|
          event = callback_event(rq)
          bound = callbacks.select { |c| CALLBACK_EVENTS.fetch(c["kind"]).include?(event) }
                           .map { |c| { "name" => c["name"], "kind" => c["kind"], "args" => bind_callback(m, cname, rq, c, event) } }
          next if bound.empty?

          (@flags["callbacks"] ||= {})[cname] = bound
          announce_callbacks(m, cname, bound)
        end
      end
    end

    # Which statements each callback follows: the terminal of the relation (`update_all`, `delete_all`, `touch_all` and `becomes!` skip callbacks, as in Rails).
    CALLBACK_EVENTS = { "after_create" => %i[create], "after_create_commit" => %i[create], "after_update_commit" => %i[update],
                        "after_destroy_commit" => %i[destroy], "after_save_commit" => %i[create update] }.freeze
    CALLBACK_RELATIONS = { create: "`insert!`", update: "`update`", destroy: "`destroy`" }.freeze
    CALLBACK_EXAMPLES = { create: "`query :create_MODEL, args: {...}, returns: :i64 do insert!(..., returning: :id) end`",
                          update: "`execute :update_MODEL, args: { id: :i64, ... } do where(id: arg(:id)).update(...) end`",
                          destroy: "`execute :destroy_MODEL, args: { id: :i64 } do where(id: arg(:id)).destroy end`" }.freeze

    # :create, :update or :destroy: the terminal call of a relation statement (the whole relation), or nil.
    def callback_event(rq)
      st = rq[:body]
      call = st.is_a?(Prism::StatementsNode) && st.body.size == 1 ? st.body[0] : nil
      return nil unless call.is_a?(Prism::CallNode)
      return callback_insert(rq) ? :create : nil if call.receiver.nil?

      { update: :update, destroy: :destroy }[call.name]
    end

    # The `insert!`/`insert` call of a relation statement (the whole relation), or nil.
    def callback_insert(rq)
      st = rq[:body]
      call = st.is_a?(Prism::StatementsNode) && st.body.size == 1 ? st.body[0] : nil
      call if call.is_a?(Prism::CallNode) && call.receiver.nil? && %i[insert! insert].include?(call.name)
    end

    def snake_name(model) = model.split("::").last.gsub(/([a-z\d])([A-Z])/, "\\1_\\2").downcase

    def bind_callback(model, cname, rq, cb, event = :create)
      node = @callback_nodes.fetch([model["name"], cb["name"]])
      cq = @flags["queries"].fetch(cb["name"])
      who = "model \"#{model["name"]}\" `#{cb["kind"]} :#{cb["name"]}` (after `#{cname}`)"
      bad(node, "#{who}: a callback cannot be the statement it follows") if cb["name"] == cname
      create_args = rq[:entry]["args"].to_h { |n, t| [n.to_s, t.to_s] }
      id_names = ["id", "#{snake_name(model["name"])}_id"]
      cq["args"].to_h do |aname, atype|
        aname = aname.to_s
        in_create = create_args.key?(aname)
        is_id = id_names.include?(aname)
        bad(node, "#{who}: its argument `#{aname}` is both an argument of `#{cname}` and the new row's id; rename one") if in_create && is_id && event == :create
        if in_create
          bad(node, "#{who}: its argument `#{aname}` is #{atype} but `#{cname}` takes `#{aname}` as #{create_args[aname]}") unless create_args[aname] == atype.to_s
          [aname, ["create", aname]]
        elsif is_id && event != :create
          bad(node, "#{who}: its argument `#{aname}` is the row's id; `#{cname}` must take it as an argument named `#{aname}` (type i64), for the callback to be bound to the row it changed")
        elsif is_id
          call = callback_insert(rq)
          returning = call.arguments&.arguments&.last.then { |h| h.is_a?(Prism::KeywordHashNode) && h.elements.any? { |e| e.is_a?(Prism::AssocNode) && e.key.is_a?(Prism::SymbolNode) && e.key.unescaped == "returning" } }
          ret = rq[:entry]["returns"]
          unless returning && ret.is_a?(Hash) && ret["type"].to_s == "i64" && atype.to_s == "i64"
            bad(node, "#{who}: its argument `#{aname}` is the new row's id, which needs `#{cname}` to `insert!(..., returning: :id)` and return :i64, and the argument to be i64")
          end
          [aname, ["id"]]
        else
          [aname, ["extra", aname]]
        end
      end
    end

    # The notice at the insert, update or destroy lists each callback, its SQL and where each argument comes from.
    def announce_callbacks(model, cname, bound)
      list = bound.each_with_index.map do |b, i|
        from = b["args"].map { |a, src| "#{a} from #{src[0] == "create" ? "the argument `#{a}`" : src[0] == "id" ? "the new row's id" : "the keyword `#{a}:` on the call"}" }.join(", ")
        "#{i + 1}. #{b["kind"]} #{b["name"]}(#{from}): #{@flags["queries"].fetch(b["name"])["sql"]}"
      end
      Notify.add(@path, @query_nodes.fetch(cname), "N-CALLBACKS",
                 "`#{cname}` of model \"#{model["name"]}\" runs its callbacks at the end of the `transaction` that calls it, before the block's final expression, " \
                 "in this order (the callbacks expand alike: one SQLite transaction): #{list.join("; ")}",
                 short: "`#{cname}` runs #{bound.size} callback(s) at the end of its `transaction`: #{bound.map { |b| b["name"] }.join(", ")}; " \
                        "`axum_dsl check` prints their SQL")
    end

    # Where the record a relation query returns comes from. A declared record is matched as always
    # (match_relation_record). A name no `record` declares is DERIVED: the compiler declares it from the fields the
    # relation selects, in selection order, at the place of the first query that names it, as if the `record` block
    # were written there. Another relation query may name a derived record only when it selects the same fields in
    # the same order. A `sql:` query never derives: check_queries still refuses its unknown record, as it did. This
    # runs before check_queries and before any body is read, so a derived record is in srv["records"] for both.
    def resolve_relation_record(srv, rq, label, ret, got, sources = nil)
      return unless ret && %w[one list].include?(ret["shape"])

      name = ret["record"]
      first = (@derived_records ||= {})[name]
      if first
        check_same_derived(rq[:node], label, name, first, got[:fields])
      elsif srv["records"].any? { |r| r["name"] == name }
        match_relation_record(srv, rq[:node], label, ret, got)
      else
        derive_record(srv, rq, label, name, got[:fields])
      end
      graph_record_fields(srv, rq[:node], name, got[:fields], sources)
    end

    # A record field read straight from an enum column of the relation's model keeps the enum's values, so a body may write
    # `row.bot?` and `row.role == :bot` (body.rb struct_field). One read from the `type` column of an inheritance family answers `is_a?`.
    def mark_enum_fields(srv, rq, ret, columns, models)
      return unless columns && ret && %w[one list].include?(ret["shape"])

      rec = srv["records"].find { |r| r["name"] == ret["record"] } or return
      rec["fields"].each do |f|
        column = columns[f["name"]] or next
        (family = models.family(rq[:model])) && column.to_s == "type" && f["sti"] = family # `row.is_a?(Rooms::Open)` (body.rb struct_field)
        values = models.enum(rq[:model], column) or next
        f["enum_values"] = values
        (prefix = models.enum_prefix(rq[:model], column)) && f["enum_prefix"] = prefix
      end
    end

    def derive_record(srv, rq, label, name, fields)
      list = fields.map { |f| { "name" => f[:name], "type" => f[:type].to_s, **(f[:optional] ? { "optional" => true } : {}) } }
      # Each earlier derived record sits before this spot, so it moves the index by one.
      srv["records"].insert(rq[:records_at] + @derived_records.size,
                            { "name" => name, "kind" => "record", "fields" => list, **located(rq[:node]) })
      @derived_records[name] = { label: label, fields: fields }
      (@record_nodes ||= {})[name] = rq[:node]
    end

    def check_same_derived(node, label, name, first, fields)
      key = ->(f) { [f[:name], f[:type].to_s, f[:optional] ? true : false] }
      shown = ->(f) { f ? "`#{f[:name]}` (:#{f[:type]}#{"?" if f[:optional]})" : "no field" }
      other = first[:fields]
      at = (0...[other.size, fields.size].max).find { |i| other[i].nil? || fields[i].nil? || key.call(other[i]) != key.call(fields[i]) }
      return unless at

      bad(node, "#{label} returns record `#{name}`, which #{first[:label]} derives from its own relation, but the two relations do not select " \
                "the same fields: field #{at + 1} is #{shown.call(other[at])} in #{first[:label]} and #{shown.call(fields[at])} here; " \
                "select the same fields in the same order, or declare `record :#{name}` and both are matched against it")
    end

    # A :time column is TEXT, held as a String, so a relation may fill a :time record field from a :string column and
    # the other way round. A :bool value (SQLite already holds it as 0 or 1) may fill an :i64 field, not the other way
    # round (an integer is not always 0 or 1); every other type must be the same.
    def same_column_type?(got, want) = got == want || [got, want].all? { |t| %w[string time].include?(t) } || (got == "bool" && want == "i64")

    # The record a relation query returns has the fields the relation selects: the same names, types and
    # optionality, in any order (the server matches columns to fields by name). Only a record that is declared
    # comes here (resolve_relation_record derives the others).
    def match_relation_record(srv, node, label, ret, got)
      return unless ret && %w[one list].include?(ret["shape"])

      rec = srv["records"].find { |r| r["name"] == ret["record"] } or return
      want = rec["fields"].reject { |f| f["from"] }
      have = got[:fields]
      show = ->(type, optional) { ":#{type}#{'?' if optional}" }
      have.each do |g|
        next if want.any? { |f| f["name"] == g[:name] }

        bad(node, "#{label}: the relation selects `#{g[:name]}` (#{show.call(g[:type], g[:optional])}), which record `#{rec['name']}` does not have " \
                  "(its fields: #{want.map { |f| f['name'] }.join(', ')})")
      end
      want.each do |f|
        g = have.find { |x| x[:name] == f["name"] }
        unless g
          bad(node, "#{label}: record `#{rec['name']}` has the field `#{f['name']}` (#{show.call(f['type'], f['optional'])}), which the relation does not select; add it to `select(...)`")
        end
        next if same_column_type?(g[:type].to_s, f["type"]) && g[:optional] == (f["optional"] ? true : false)

        bad(node, "#{label}: field `#{f['name']}` is #{show.call(f['type'], f['optional'])} in record `#{rec['name']}`, " \
                  "but the relation gives #{show.call(g[:type], g[:optional])}")
      end
    end
  end
end
