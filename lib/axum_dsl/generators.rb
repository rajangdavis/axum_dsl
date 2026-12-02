# frozen_string_literal: true

require "fileutils"

module AxumDsl
  # Rails-style application and code generators (`axum_dsl new`, `axum_dsl generate` / `g`).
  # Every generated `.rbst` file is valid Ruby* accepted by `AxumDsl.read` / `axum_dsl check`.
  module Generators
    class Error < StandardError; end

    APP_NAME_RE = /\A[A-Za-z][A-Za-z0-9_-]*\z/
    IDENT_RE = /\A[A-Za-z][A-Za-z0-9_]*\z/
    DATABASES = %w[sqlite mysql].freeze
    TYPES = %w[model migration controller scaffold authentication job mailer].freeze

    FIELD_TYPES = {
      "string"     => { schema: "string",   dsl: :string, sqlite: "TEXT NOT NULL",              mysql: "VARCHAR(255) NOT NULL",      default_expr: '""',   input: "text",     fixture: "Sample" }.freeze,
      "text"       => { schema: "text",     dsl: :string, sqlite: "TEXT NOT NULL",              mysql: "TEXT NOT NULL",              default_expr: '""',   input: "textarea", fixture: "Sample text" }.freeze,
      "integer"    => { schema: "integer",  dsl: :i64,    sqlite: "INTEGER NOT NULL",           mysql: "INT NOT NULL",               default_expr: "0",     input: "number",   fixture: "1" }.freeze,
      "bigint"     => { schema: "bigint",   dsl: :i64,    sqlite: "INTEGER NOT NULL",           mysql: "BIGINT NOT NULL",            default_expr: "0",     input: "number",   fixture: "1" }.freeze,
      "float"      => { schema: "float",    dsl: :f64,    sqlite: "REAL NOT NULL",              mysql: "DOUBLE NOT NULL",            default_expr: "0.0",   input: "number",   fixture: "1.5" }.freeze,
      "boolean"    => { schema: "boolean",  dsl: :bool,   sqlite: "INTEGER NOT NULL DEFAULT 0", mysql: "TINYINT(1) NOT NULL DEFAULT 0", default_expr: "false", input: "checkbox", fixture: "false" }.freeze,
      "datetime"   => { schema: "datetime", dsl: :string, sqlite: "TEXT NOT NULL",              mysql: "DATETIME NOT NULL",          default_expr: '""',   input: "text",     fixture: "2026-01-01T00:00:00Z" }.freeze,
      "date"       => { schema: "date",     dsl: :string, sqlite: "TEXT NOT NULL",              mysql: "DATE NOT NULL",              default_expr: '""',   input: "date",     fixture: "2026-01-01" }.freeze,
      "references" => { schema: "bigint",   dsl: :i64,    sqlite: "INTEGER NOT NULL",           mysql: "BIGINT NOT NULL",            default_expr: "0",     input: "number",   fixture: "1", ref: true }.freeze
    }.freeze

    Field = Struct.new(:name, :column, :type, :spec, :ref_model, keyword_init: true)

    module_function

    def new_app(name, out: nil, api: false, database: "sqlite", force: false)
      unless name.to_s.match?(APP_NAME_RE)
        raise Error, "invalid app name #{name.inspect}; use letters, digits, underscores or hyphens starting with a letter"
      end
      db = database.to_s.downcase
      unless DATABASES.include?(db)
        raise Error, "unsupported database #{database.inspect} (expected: #{DATABASES.join(', ')})"
      end

      dir = out ? out.to_s : name.to_s
      app_file = File.join(dir, "config", "application.rbst")
      if File.exist?(app_file) && !force
        raise Error, "#{app_file} already exists; pass --force to overwrite"
      end

      snake = name.to_s.tr("-", "_").downcase
      title = camelize(snake)
      created = []

      write_file(dir, "config/application.rbst", app_rbst_template(snake, api: api, database: db), created, force: force)
      write_file(dir, "config/routes.rbst", routes_rbst_template(api: api), created, force: force)
      write_file(dir, "app/controllers/application_controller.rbst", "application_controller do\nend\n", created, force: force)
      write_file(dir, "db/schema.rb", initial_schema_rb, created, force: force)
      write_file(dir, "db/migrate/.keep", "", created, force: true)
      write_file(dir, "test/fixtures/.keep", "", created, force: true)
      write_file(dir, "README.md", readme_template(title, snake, api: api, database: db), created, force: force)
      write_file(dir, ".gitignore", gitignore_template, created, force: force)

      unless api
        write_file(dir, "app/views/layouts/application.html", layout_template(title), created, force: force)
        write_file(dir, "app/views/home/index.html", home_view_template(title), created, force: force)
      end

      { dir: dir, created: created }
    end

    def generate(type, name = nil, args = [], dir: ".", force: false)
      t = type.to_s.downcase
      unless TYPES.include?(t)
        raise Error, "unknown generator #{type.inspect} (expected: #{TYPES.join(', ')})"
      end

      case t
      when "model"          then generate_model(dir, require_name(t, name), args, force: force)
      when "migration"      then generate_migration(dir, require_name(t, name), args, force: force)
      when "controller"     then generate_controller(dir, require_name(t, name), args, force: force)
      when "scaffold"       then generate_scaffold(dir, require_name(t, name), args, force: force)
      when "authentication" then generate_authentication(dir, force: force)
      when "job"            then generate_job(dir, require_name(t, name), force: force)
      when "mailer"         then generate_mailer(dir, require_name(t, name), force: force)
      end
    end

    def generate_model(dir, name, field_specs, force: false)
      fields = parse_fields(field_specs)
      snake = underscore(name)
      camel = camelize(snake)
      table = pluralize(snake)
      db = detect_database(dir)
      ts = next_timestamp(dir)
      created = []

      write_file(dir, "app/models/#{snake}.rbst", model_template(dir, camel, table, fields), created, force: force)
      write_file(dir, "db/migrate/#{ts}_create_#{table}.sql", create_table_sql(table, fields, dialect: db), created, force: force)
      if append_table_to_schema_rb(dir, table, fields, version: ts)
        created << File.join(dir, "db/schema.rb")
      end
      write_file(dir, "test/fixtures/#{table}.yml", fixture_template(snake, fields), created, force: force)
      { created: created }
    end

    def generate_migration(dir, name, field_specs, force: false)
      fields = parse_fields(field_specs)
      snake = underscore(name)
      db = detect_database(dir)
      ts = next_timestamp(dir)
      created = []

      sql = migration_sql(snake, fields, dialect: db)
      write_file(dir, "db/migrate/#{ts}_#{snake}.sql", sql, created, force: force)
      { created: created }
    end

    def generate_controller(dir, name, actions, force: false)
      base = underscore(name).sub(/_controller\z/, "")
      raise Error, "invalid controller name #{name.inspect}" unless base.match?(IDENT_RE)

      acts = actions.map { |a| underscore(a) }.uniq
      acts.each { |a| raise Error, "invalid action name #{a.inspect}" unless a.match?(IDENT_RE) }
      has_views = File.directory?(File.join(dir, "app/views"))
      created = []

      lines = ["controller do"]
      acts.each_with_index do |act, idx|
        lines << "" if idx > 0
        lines << "  def #{act}"
        if has_views
          lines << "    render \"#{base}/#{act}\""
        else
          lines << "    text(\"#{base}##{act}\")"
        end
        lines << "  end"
      end
      lines << "end"
      lines << ""

      write_file(dir, "app/controllers/#{base}_controller.rbst", lines.join("\n"), created, force: force)
      if has_views
        acts.each do |act|
          view_html = "<h1>#{camelize(base)}##{act}</h1>\n<p>Find me in app/views/#{base}/#{act}.html</p>\n"
          write_file(dir, "app/views/#{base}/#{act}.html", view_html, created, force: force)
        end
      end
      { created: created }
    end

    def generate_scaffold(dir, name, field_specs, force: false)
      fields = parse_fields(field_specs)
      snake = underscore(name)
      camel = camelize(snake)
      plural = pluralize(snake)
      api_mode = !File.directory?(File.join(dir, "app/views"))
      created = []

      model_res = generate_model(dir, name, field_specs, force: force)
      created.concat(model_res[:created])

      ctrl_src = scaffold_controller_template(snake, camel, plural, fields, api: api_mode)
      write_file(dir, "app/controllers/#{plural}_controller.rbst", ctrl_src, created, force: force)

      unless api_mode
        has_csrf = app_has_csrf?(dir)
        write_file(dir, "app/views/#{plural}/index.html", scaffold_index_view(snake, camel, plural, fields, csrf: has_csrf), created, force: force)
        write_file(dir, "app/views/#{plural}/show.html", scaffold_show_view(snake, camel, plural, fields, csrf: has_csrf), created, force: force)
        write_file(dir, "app/views/#{plural}/new.html", scaffold_form_view(snake, camel, plural, fields, edit: false, csrf: has_csrf), created, force: force)
        write_file(dir, "app/views/#{plural}/edit.html", scaffold_form_view(snake, camel, plural, fields, edit: true, csrf: has_csrf), created, force: force)
      end

      route_line = api_mode ? "resources :#{plural}, only: %i[index show create update destroy]" : "resources :#{plural}"
      if append_route(dir, route_line)
        created << File.join(dir, "config/routes.rbst")
      end
      { created: created.uniq }
    end

    def generate_authentication(dir, force: false)
      db = detect_database(dir)
      ts = next_timestamp(dir)
      api_mode = !File.directory?(File.join(dir, "app/views"))
      has_csrf = app_has_csrf?(dir)
      created = []

      user_fields = [
        Field.new(name: "email_address", column: "email_address", type: "string", spec: FIELD_TYPES["string"]),
        Field.new(name: "password_digest", column: "password_digest", type: "string", spec: FIELD_TYPES["string"])
      ]
      session_fields = [
        Field.new(name: "user", column: "user_id", type: "references", spec: FIELD_TYPES["references"], ref_model: "User"),
        Field.new(name: "token", column: "token", type: "string", spec: FIELD_TYPES["string"]),
        Field.new(name: "ip_address", column: "ip_address", type: "string", spec: FIELD_TYPES["string"]),
        Field.new(name: "user_agent", column: "user_agent", type: "string", spec: FIELD_TYPES["string"])
      ]

      sql = [
        create_table_sql("users", user_fields, dialect: db, unique_cols: ["email_address"]).chomp,
        "",
        create_table_sql("sessions", session_fields, dialect: db, unique_cols: ["token"]).chomp,
        ""
      ].join("\n")
      write_file(dir, "db/migrate/#{ts}_create_authentication.sql", sql, created, force: force)

      schema_changed = false
      schema_changed |= append_table_to_schema_rb(dir, "users", user_fields, version: ts, unique_cols: ["email_address"])
      schema_changed |= append_table_to_schema_rb(dir, "sessions", session_fields, version: ts, unique_cols: ["token"])
      created << File.join(dir, "db/schema.rb") if schema_changed

      user_model = <<~RUBY
        model :User, table: :users do
          has_many :sessions, model: :Session, dependent: :delete_all
          has_secure_password lookup: :by_email

          query :by_email, args: { email_address: :string }, returns: :UserAuth? do
            where(email_address: arg(:email_address)).select(:id, :email_address, :password_digest)
          end

          query :user_for_session, args: { token: :string }, returns: :UserAuth?, sql: <<~SQL
            SELECT users.id AS id, users.email_address AS email_address, users.password_digest AS password_digest
            FROM users JOIN sessions ON sessions.user_id = users.id WHERE sessions.token = :token LIMIT 1
          SQL
        end
      RUBY

      session_model = <<~RUBY
        model :Session, table: :sessions do
          belongs_to :user, model: :User
        end
      RUBY

      write_file(dir, "app/models/user.rbst", user_model, created, force: force)
      write_file(dir, "app/models/session.rbst", session_model, created, force: force)

      if wire_auth_into_application_rbst(dir)
        created << File.join(dir, "config/application.rbst")
      end
      if wire_auth_into_application_controller(dir)
        created << File.join(dir, "app/controllers/application_controller.rbst")
      end

      sessions_ctrl = auth_sessions_controller_template(api: api_mode)
      write_file(dir, "app/controllers/sessions_controller.rbst", sessions_ctrl, created, force: force)

      unless api_mode
        write_file(dir, "app/views/sessions/new.html", auth_login_view_template(csrf: has_csrf), created, force: force)
      end

      if wire_auth_routes(dir)
        created << File.join(dir, "config/routes.rbst")
      end
      { created: created.uniq }
    end

    def generate_job(dir, name, force: false)
      base = underscore(name).sub(/_job\z/, "")
      raise Error, "invalid job name #{name.inspect}" unless base.match?(IDENT_RE)

      camel = camelize(base)
      created = []
      src = <<~RUBY
        # Durable background job (`#{camel}Job`).
        # Enqueue from a route or controller with `#{camel}Job.perform_later` (or `perform_later_in(60)`).
        job :#{camel}Job, queue: :default, retries: 3 do
          "#{base}_job"
        end
      RUBY
      write_file(dir, "app/jobs/#{base}_job.rbst", src, created, force: force)
      { created: created }
    end

    def generate_mailer(dir, name, force: false)
      base = underscore(name).sub(/_mailer\z/, "")
      raise Error, "invalid mailer name #{name.inspect}" unless base.match?(IDENT_RE)

      camel = camelize(base)
      created = []
      src = <<~RUBY
        # Declarative mailer (`#{camel}Mailer`).
        # Deliver with `#{camel}Mailer.welcome(to: "user@example.com").deliver_later` (or `.deliver_now`).
        mailer :#{camel}Mailer, from: "noreply@example.com" do
          email :welcome, args: { to: :string } do |to|
            mail(to: to, subject: "Welcome from #{camel}Mailer", text: "Hello, \#{to}")
          end
        end
      RUBY
      write_file(dir, "app/mailers/#{base}_mailer.rbst", src, created, force: force)
      { created: created }
    end

    # --- Helpers ---

    def require_name(gen_type, name)
      raise Error, "generator `#{gen_type}` requires a NAME argument" if name.nil? || name.to_s.strip.empty?

      name.to_s.strip
    end
    private_class_method :require_name

    def parse_fields(specs)
      specs.to_a.map do |spec|
        raw_name, raw_type = spec.to_s.split(":", 2)
        raw_type = "string" if raw_type.nil? || raw_type.empty?
        fname = underscore(raw_name)
        raise Error, "invalid field name #{raw_name.inspect}" unless fname.match?(IDENT_RE)

        ftype = raw_type.downcase
        info = FIELD_TYPES[ftype]
        raise Error, "unsupported field type #{raw_type.inspect} (expected: #{FIELD_TYPES.keys.join(', ')})" unless info

        col = info[:ref] ? (fname.end_with?("_id") ? fname : "#{fname}_id") : fname
        ref_model = info[:ref] ? camelize(fname.sub(/_id\z/, "")) : nil
        Field.new(name: fname, column: col, type: ftype, spec: info, ref_model: ref_model)
      end
    end
    private_class_method :parse_fields

    def underscore(name)
      name.to_s.strip
        .gsub("::", "_")
        .tr("-", "_")
        .gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2")
        .gsub(/([a-z\d])([A-Z])/, "\\1_\\2")
        .downcase
    end
    private_class_method :underscore

    def camelize(name)
      name.to_s.split(/[\s_-]+/).reject(&:empty?).map(&:capitalize).join
    end
    private_class_method :camelize

    def pluralize(name)
      s = name.to_s
      return s if s.end_with?("s")
      return "#{s[0..-2]}ies" if s.end_with?("y") && !%w[a e i o u].include?(s[-2])
      return "#{s}es" if s.match?(/(?:ch|sh|x|z)\z/)

      "#{s}s"
    end
    private_class_method :pluralize

    def next_timestamp(dir)
      base = Time.now.utc.strftime("%Y%m%d%H%M%S").to_i
      existing = Dir.glob(File.join(dir, "db/migrate/*.sql")).map { |p| File.basename(p)[/\A(\d+)/, 1].to_i }
      ts = [base, existing.max.to_i + 1].max
      format("%014d", ts)
    end
    private_class_method :next_timestamp

    def detect_database(dir)
      app = File.join(dir, "config/application.rbst")
      return "sqlite" unless File.file?(app)

      File.read(app).include?("database :mysql") ? "mysql" : "sqlite"
    end
    private_class_method :detect_database

    def app_has_csrf?(dir)
      app = File.join(dir, "config/application.rbst")
      return false unless File.file?(app)

      File.read(app).include?("use_layer :csrf")
    end
    private_class_method :app_has_csrf?

    def write_file(dir, rel, content, created, force: false)
      path = File.join(dir, rel)
      if File.exist?(path) && !force
        raise Error, "#{path} already exists; pass --force to overwrite"
      end
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
      created << path
    end
    private_class_method :write_file

    def app_rbst_template(snake, api:, database:)
      db_line = if database == "mysql"
                  "database :mysql, url: \"mysql://root@127.0.0.1:3306/#{snake}_development\", env: \"DATABASE_URL\""
                else
                  "database :sqlite, path: \"storage/#{snake}.sqlite3\", env: \"DATABASE_PATH\""
                end
      lines = [
        "# typed: false",
        "server \"#{snake}\", version: \"0.1.0\"",
        "set :port, 3000",
        ""
      ]
      unless api
        lines.concat([
          "set :layout, \"layouts/application\"",
          "setting :secret_key, env: \"SECRET_KEY_BASE\", secret: true",
          "cookies secret: :secret_key",
          "use_layer :csrf",
          "use_layer :method_override",
          ""
        ])
      end
      lines.concat([
        db_line,
        "query :db_ping, args: {}, returns: :i64, sql: \"SELECT 1\"",
        ""
      ])
      lines.join("\n")
    end
    private_class_method :app_rbst_template

    def routes_rbst_template(api:)
      if api
        <<~RUBY
          fragment do
            get "/up", description: "Health check" do
              text(db_ping == 1 ? "ok" : "error")
            end
          end
        RUBY
      else
        <<~RUBY
          fragment do
            get "/", description: "Home page" do
              render "home/index"
            end

            get "/up", description: "Health check" do
              text(db_ping == 1 ? "ok" : "error")
            end
          end
        RUBY
      end
    end
    private_class_method :routes_rbst_template

    def initial_schema_rb
      <<~RUBY
        ActiveRecord::Schema[8.0].define(version: 0) do
        end
      RUBY
    end
    private_class_method :initial_schema_rb

    def layout_template(title)
      <<~HTML
        <!DOCTYPE html>
        <html>
          <head>
            <meta charset="utf-8">
            <title>#{title}</title>
          </head>
          <body>
            {{ yield }}
          </body>
        </html>
      HTML
    end
    private_class_method :layout_template

    def home_view_template(title)
      <<~HTML
        <main>
          <h1>Welcome to #{title}</h1>
          <p>Your axum_dsl application is ready.</p>
        </main>
      HTML
    end
    private_class_method :home_view_template

    def readme_template(title, snake, api:, database:)
      mode = api ? "API-only" : "Full-stack"
      <<~MD
        # #{title}

        Generated with `axum_dsl new #{snake}` (#{mode}, #{database}).

        ## Commands

        - `axum_dsl check config/application.rbst` — type-check the app
        - `axum_dsl routes` — inspect compiled routes
        - `axum_dsl build config/application.rbst` — compile the Rust service
        - `axum_dsl run config/application.rbst` — build and start the server
      MD
    end
    private_class_method :readme_template

    def gitignore_template
      <<~TXT
        /build/
        /storage/*.sqlite3
        /storage/*.sqlite3-*
        /config/master.key
        /config/credentials/*.key
      TXT
    end
    private_class_method :gitignore_template

    def model_template(dir, camel, table, fields)
      lines = ["model :#{camel}, table: :#{table} do"]
      fields.select { |f| f.spec[:ref] }.each do |f|
        assoc = f.name.sub(/_id\z/, "")
        target_file = File.join(dir, "app/models/#{assoc}.rbst")
        if File.file?(target_file)
          lines << "  belongs_to :#{assoc}, model: :#{f.ref_model}"
        else
          lines << "  # belongs_to :#{assoc}, model: :#{f.ref_model}"
        end
      end
      lines << "end"
      lines << ""
      lines.join("\n")
    end
    private_class_method :model_template

    def create_table_sql(table, fields, dialect: "sqlite", unique_cols: [])
      pk = dialect == "mysql" ? "id BIGINT AUTO_INCREMENT PRIMARY KEY" : "id INTEGER PRIMARY KEY AUTOINCREMENT"
      cols = ["  #{pk}"]
      fields.each do |f|
        col_sql = dialect == "mysql" ? f.spec[:mysql] : f.spec[:sqlite]
        cols << "  #{f.column} #{col_sql}"
      end
      ts_sql = dialect == "mysql" ? "DATETIME" : "TEXT"
      cols << "  created_at #{ts_sql}"
      cols << "  updated_at #{ts_sql}"
      stmts = ["CREATE TABLE IF NOT EXISTS #{table} (\n#{cols.join(",\n")}\n);"]
      fields.select { |f| f.spec[:ref] }.each do |f|
        stmts << "CREATE INDEX IF NOT EXISTS index_#{table}_on_#{f.column} ON #{table} (#{f.column});"
      end
      unique_cols.each do |ucol|
        stmts << "CREATE UNIQUE INDEX IF NOT EXISTS index_#{table}_on_#{ucol} ON #{table} (#{ucol});"
      end
      stmts.join("\n") + "\n"
    end
    private_class_method :create_table_sql

    def migration_sql(snake, fields, dialect: "sqlite")
      if (m = snake.match(/\Acreate_(.+)\z/)) && !fields.empty?
        return create_table_sql(m[1], fields, dialect: dialect)
      end
      if (m = snake.match(/\Aadd_.+_to_(.+)\z/)) && !fields.empty?
        table = m[1]
        return fields.map do |f|
          col_sql = dialect == "mysql" ? f.spec[:mysql] : f.spec[:sqlite]
          "ALTER TABLE #{table} ADD COLUMN #{f.column} #{col_sql};"
        end.join("\n") + "\n"
      end
      "-- Migration: #{snake}\n"
    end
    private_class_method :migration_sql

    def append_table_to_schema_rb(dir, table, fields, version:, unique_cols: [])
      path = File.join(dir, "db/schema.rb")
      return false unless File.file?(path)

      src = File.read(path)
      return false if src.include?("create_table \"#{table}\"")

      block = ["  create_table \"#{table}\", force: :cascade do |t|"]
      fields.each do |f|
        if f.type == "boolean"
          block << "    t.boolean \"#{f.column}\", default: false, null: false"
        else
          block << "    t.#{f.spec[:schema]} \"#{f.column}\", null: false"
        end
      end
      block << "    t.datetime \"created_at\""
      block << "    t.datetime \"updated_at\""
      fields.select { |f| f.spec[:ref] }.each do |f|
        block << "    t.index [\"#{f.column}\"], name: \"index_#{table}_on_#{f.column}\""
      end
      unique_cols.each do |ucol|
        block << "    t.index [\"#{ucol}\"], name: \"index_#{table}_on_#{ucol}\", unique: true"
      end
      block << "  end"

      updated = src.sub(/version:\s*\d+(?:_\d+)*/, "version: #{version}")
      idx = updated.rindex(/^end\s*$/)
      raise Error, "#{path} is missing a closing `end`" unless idx

      prefix = updated[0...idx].rstrip
      sep = prefix.end_with?("do") ? "\n" : "\n\n"
      File.write(path, "#{prefix}#{sep}#{block.join("\n")}\nend\n")
      true
    end
    private_class_method :append_table_to_schema_rb

    def fixture_template(snake, fields)
      lines = ["one:"]
      if fields.empty?
        lines << "  # name: sample"
      else
        fields.each { |f| lines << "  #{f.column}: #{f.spec[:fixture]}" }
      end
      lines.join("\n") + "\n"
    end
    private_class_method :fixture_template

    def scaffold_controller_template(snake, camel, plural, fields, api:)
      param_keys = fields.map { |f| ":#{f.column}" }.join(", ")
      assign_pairs = fields.map do |f|
        "#{f.column}: #{snake}_params[:#{f.column}] || #{f.spec[:default_expr]}"
      end.join(", ")
      expect_line = fields.empty? ? nil : "#{snake}_params = params.expect(#{snake}: [#{param_keys}])"
      create_call = fields.empty? ? "#{camel}.create!" : "#{camel}.create!(#{assign_pairs})"
      update_call = fields.empty? ? "" : "#{camel}.where(id: params[:id]).update_all(#{assign_pairs})"

      lines = ["controller do"]
      if api
        lines.concat([
          "  def index",
          "    json(#{camel}.all)",
          "  end",
          "",
          "  def show",
          "    json(#{camel}.find(params[:id]))",
          "  end",
          "",
          "  def create",
          *(expect_line ? ["    #{expect_line}"] : []),
          "    id = #{create_call}",
          "    json(#{camel}.find(id))",
          "  end",
          "",
          "  def update",
          *(expect_line ? ["    #{expect_line}"] : []),
          *(update_call.empty? ? [] : ["    #{update_call}"]),
          "    json(#{camel}.find(params[:id]))",
          "  end",
          "",
          "  def destroy",
          "    #{camel}.where(id: params[:id]).destroy",
          "    head(204)",
          "  end"
        ])
      else
        lines.concat([
          "  def index",
          "    @#{plural} = #{camel}.all",
          "    render \"#{plural}/index\"",
          "  end",
          "",
          "  def show",
          "    @#{snake} = #{camel}.find(params[:id])",
          "    render \"#{plural}/show\"",
          "  end",
          "",
          "  def new",
          "    render \"#{plural}/new\"",
          "  end",
          "",
          "  def create",
          *(expect_line ? ["    #{expect_line}"] : []),
          "    id = #{create_call}",
          "    redirect_to(\"/#{plural}/\#{id}\")",
          "  end",
          "",
          "  def edit",
          "    @#{snake} = #{camel}.find(params[:id])",
          "    render \"#{plural}/edit\"",
          "  end",
          "",
          "  def update",
          *(expect_line ? ["    #{expect_line}"] : []),
          *(update_call.empty? ? [] : ["    #{update_call}"]),
          "    redirect_to(\"/#{plural}/\#{params[:id]}\")",
          "  end",
          "",
          "  def destroy",
          "    #{camel}.where(id: params[:id]).destroy",
          "    redirect_to(\"/#{plural}\")",
          "  end"
        ])
      end
      lines << "end"
      lines << ""
      lines.join("\n")
    end
    private_class_method :scaffold_controller_template

    def scaffold_index_view(snake, camel, plural, fields, csrf:)
      cols = fields.map { |f| "<span>{{ #{snake}.#{f.column} }}</span>" }.join(" ")
      <<~HTML
        <h1>#{camelize(plural)}</h1>
        <p><a href="/#{plural}/new">New #{camel}</a></p>
        <ul>
          {% for #{snake} in @#{plural} %}
            <li>
              <a href="/#{plural}/{{ #{snake}.id }}">\#{{ #{snake}.id }}</a> #{cols}
            </li>
          {% endfor %}
        </ul>
      HTML
    end
    private_class_method :scaffold_index_view

    def scaffold_show_view(snake, camel, plural, fields, csrf:)
      rows = fields.map { |f| "  <dt>#{camelize(f.column)}</dt><dd>{{ @#{snake}.#{f.column} }}</dd>" }.join("\n")
      csrf_input = csrf ? "\n  <input type=\"hidden\" name=\"authenticity_token\" value=\"{{ csrf_token }}\">" : ""
      <<~HTML
        <h1>#{camel} \#{{ @#{snake}.id }}</h1>
        <dl>
        #{rows}
        </dl>
        <p><a href="/#{plural}/{{ @#{snake}.id }}/edit">Edit</a> | <a href="/#{plural}">Back</a></p>
        <form method="post" action="/#{plural}/{{ @#{snake}.id }}">#{csrf_input}
          <input type="hidden" name="_method" value="delete">
          <button type="submit">Delete</button>
        </form>
      HTML
    end
    private_class_method :scaffold_show_view

    def scaffold_form_view(snake, camel, plural, fields, edit:, csrf:)
      action = edit ? "/#{plural}/{{ @#{snake}.id }}" : "/#{plural}"
      title = edit ? "Edit #{camel}" : "New #{camel}"
      csrf_input = csrf ? "  <input type=\"hidden\" name=\"authenticity_token\" value=\"{{ csrf_token }}\">\n" : ""
      method_input = edit ? "  <input type=\"hidden\" name=\"_method\" value=\"patch\">\n" : ""
      inputs = fields.map do |f|
        val = edit ? " value=\"{{ @#{snake}.#{f.column} }}\"" : ""
        if f.spec[:input] == "textarea"
          inner = edit ? "{{ @#{snake}.#{f.column} }}" : ""
          "  <p><label>#{camelize(f.column)} <textarea name=\"#{snake}[#{f.column}]\">#{inner}</textarea></label></p>"
        else
          "  <p><label>#{camelize(f.column)} <input type=\"#{f.spec[:input]}\" name=\"#{snake}[#{f.column}]\"#{val}></label></p>"
        end
      end.join("\n")
      <<~HTML
        <h1>#{title}</h1>
        <form method="post" action="#{action}">
        #{csrf_input}#{method_input}#{inputs}
          <button type="submit">Save</button>
        </form>
        <p><a href="/#{plural}">Back</a></p>
      HTML
    end
    private_class_method :scaffold_form_view

    def append_route(dir, line)
      path = File.join(dir, "config/routes.rbst")
      if File.file?(path)
        src = File.read(path)
        return false if src.include?(line)

        idx = src.rindex(/^end\s*$/)
        raise Error, "#{path} is missing a closing `end`" unless idx

        prefix = src[0...idx].rstrip
        File.write(path, "#{prefix}\n\n  #{line}\nend\n")
      else
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "fragment do\n  #{line}\nend\n")
      end
      true
    end
    private_class_method :append_route

    def wire_auth_into_application_rbst(dir)
      path = File.join(dir, "config/application.rbst")
      return false unless File.file?(path)

      src = File.read(path)
      additions = []
      unless src.include?("setting :secret_key")
        additions << "setting :secret_key, env: \"SECRET_KEY_BASE\", secret: true"
      end
      unless src.include?("cookies secret:")
        additions << "cookies secret: :secret_key"
      end
      unless src.include?("record :UserAuth")
        additions << <<~RUBY.chomp
          record :UserAuth do
            field :id, :i64
            field :email_address, :string
            field :password_digest, :string
          end
        RUBY
      end
      unless src.include?("params :SessionLogin")
        additions << <<~RUBY.chomp
          params :SessionLogin do
            field :email_address, :string, in: :form
            field :password, :string, in: :form
          end
        RUBY
      end
      unless src.include?("current :user")
        additions << <<~RUBY.chomp
          current :user, returns: :UserAuth?, required: :authenticate do
            token = cookie(:session_token)
            token.nil? ? nil : user_for_session(token: token)
          end
        RUBY
      end
      return false if additions.empty?

      sep = src.end_with?("\n") ? "\n" : "\n\n"
      File.write(path, "#{src}#{sep}#{additions.join("\n\n")}\n")
      true
    end
    private_class_method :wire_auth_into_application_rbst

    def wire_auth_into_application_controller(dir)
      path = File.join(dir, "app/controllers/application_controller.rbst")
      filter = <<~RUBY.chomp
        before_action :authenticate do
          return redirect_to("/session/new") if current(:user).nil?
          "continue"
        end
      RUBY
      if File.file?(path)
        src = File.read(path)
        return false if src.include?("before_action :authenticate")

        idx = src.rindex(/^end\s*$/)
        raise Error, "#{path} is missing a closing `end`" unless idx

        indented = filter.lines.map { |l| "  #{l}" }.join
        prefix = src[0...idx].rstrip
        File.write(path, "#{prefix}\n#{indented}\nend\n")
      else
        FileUtils.mkdir_p(File.dirname(path))
        indented = filter.lines.map { |l| "  #{l}" }.join
        File.write(path, "application_controller do\n#{indented}\nend\n")
      end
      true
    end
    private_class_method :wire_auth_into_application_controller

    def auth_sessions_controller_template(api:)
      new_body = api ? '    text("login")' : '    render "sessions/new"'
      <<~RUBY
        controller do
          def new
        #{new_body}
          end

          def create
            user = authenticate_user_by(email_address: params[:email_address], password: params[:password])
            return render plain: "Invalid email or password", status: :unauthorized if user.nil?

            token = random_token
            Session.create!(user_id: user.id, token: token, ip_address: request_ip, user_agent: user_agent)
            set_cookie :session_token, token, http_only: true, same_site: :lax, permanent: true
            redirect_to("/")
          end

          def destroy
            token = cookie(:session_token)
            return redirect_to("/session/new") if token.nil?

            Session.where(token: token).destroy
            delete_cookie :session_token
            redirect_to("/session/new")
          end
        end
      RUBY
    end
    private_class_method :auth_sessions_controller_template

    def auth_login_view_template(csrf:)
      csrf_input = csrf ? "  <input type=\"hidden\" name=\"authenticity_token\" value=\"{{ csrf_token }}\">\n" : ""
      <<~HTML
        <h1>Sign in</h1>
        <form method="post" action="/session">
        #{csrf_input}  <p><label>Email <input type="email" name="email_address" required></label></p>
          <p><label>Password <input type="password" name="password" required></label></p>
          <button type="submit">Sign in</button>
        </form>
      HTML
    end
    private_class_method :auth_login_view_template

    def wire_auth_routes(dir)
      path = File.join(dir, "config/routes.rbst")
      changed = false
      if File.file?(path)
        src = File.read(path)
        if src.include?("get \"/up\"") && !src.include?("skip: [:authenticate]")
          updated = src.sub(/get "\/up"(, description: "Health check")? do/, 'get "/up"\1, skip: [:authenticate] do')
          if updated != src
            File.write(path, updated)
            changed = true
          end
        end
      end
      changed |= append_route(dir, "resource :session, only: [:new, :create, :destroy], params: { create: :SessionLogin }, skip: { new: [:authenticate], create: [:authenticate] }")
      changed
    end
    private_class_method :wire_auth_routes
  end
end
