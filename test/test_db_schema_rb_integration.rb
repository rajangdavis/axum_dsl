# frozen_string_literal: true

# End-to-end wiring & integration tests for Rails `db/schema.rb` single schema source of truth (RR1 Slice 2).
#
#   ruby -Ilib -Itest test/test_db_schema_rb_integration.rb
#   AXUM_CARGO=1 ruby -Ilib -Itest test/test_db_schema_rb_integration.rb
require "minitest/autorun"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require "tmpdir"
require "axum_dsl"

class TestDbSchemaRbIntegration < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  EXE = File.expand_path("../exe/axum_dsl", __dir__)

  ROOMS_SCHEMA_RB = <<~'RB'
    ActiveRecord::Schema[8.2].define(version: 2025_12_12_154340) do
      create_table "users", force: :cascade do |t|
        t.string "email", null: false
        t.string "name", null: false
        t.datetime "created_at", null: false
        t.datetime "updated_at", null: false
        t.index ["email"], name: "index_users_on_email", unique: true
      end

      create_table "rooms", force: :cascade do |t|
        t.string "name"
        t.string "kind", default: "open", null: false
        t.bigint "creator_id", null: false
        t.datetime "created_at", null: false
        t.datetime "updated_at", null: false
        t.index ["creator_id"], name: "index_rooms_on_creator_id"
      end

      add_foreign_key "rooms", "users", column: "creator_id"
      create_virtual_table "room_search_index", "fts5", ["name", "tokenize=porter"]
    end
  RB

  CAMPFIRE_SCHEMA_RB = <<~'RB'
    ActiveRecord::Schema[8.2].define(version: 2025_12_12_154340) do
      create_table "accounts", force: :cascade do |t|
        t.datetime "created_at", null: false
        t.text "custom_styles"
        t.string "join_code", null: false
        t.string "name", null: false
        t.json "settings"
        t.integer "singleton_guard", default: 0, null: false
        t.datetime "updated_at", null: false
        t.index ["singleton_guard"], name: "index_accounts_on_singleton_guard", unique: true
      end

      create_table "action_text_rich_texts", force: :cascade do |t|
        t.text "body"
        t.datetime "created_at", null: false
        t.string "name", null: false
        t.bigint "record_id", null: false
        t.string "record_type", null: false
        t.datetime "updated_at", null: false
        t.index ["record_type", "record_id", "name"], name: "index_action_text_rich_texts_uniqueness", unique: true
      end

      create_table "active_storage_attachments", force: :cascade do |t|
        t.bigint "blob_id", null: false
        t.datetime "created_at", null: false
        t.string "name", null: false
        t.bigint "record_id", null: false
        t.string "record_type", null: false
        t.index ["blob_id"], name: "index_active_storage_attachments_on_blob_id"
        t.index ["record_type", "record_id", "name", "blob_id"], name: "index_active_storage_attachments_uniqueness", unique: true
      end

      create_table "active_storage_blobs", force: :cascade do |t|
        t.bigint "byte_size", null: false
        t.string "checksum"
        t.string "content_type"
        t.datetime "created_at", null: false
        t.string "filename", null: false
        t.string "key", null: false
        t.text "metadata"
        t.string "service_name", null: false
        t.index ["key"], name: "index_active_storage_blobs_on_key", unique: true
      end

      create_table "active_storage_variant_records", force: :cascade do |t|
        t.bigint "blob_id", null: false
        t.string "variation_digest", null: false
        t.index ["blob_id", "variation_digest"], name: "index_active_storage_variant_records_uniqueness", unique: true
      end

      create_table "bans", force: :cascade do |t|
        t.datetime "created_at", null: false
        t.string "ip_address", null: false
        t.datetime "updated_at", null: false
        t.integer "user_id", null: false
        t.index ["ip_address"], name: "index_bans_on_ip_address"
        t.index ["user_id"], name: "index_bans_on_user_id"
      end

      create_table "boosts", force: :cascade do |t|
        t.integer "booster_id", null: false
        t.string "content", limit: 16, null: false
        t.datetime "created_at", null: false
        t.integer "message_id", null: false
        t.datetime "updated_at", null: false
        t.index ["booster_id"], name: "index_boosts_on_booster_id"
        t.index ["message_id"], name: "index_boosts_on_message_id"
      end

      create_table "memberships", force: :cascade do |t|
        t.datetime "connected_at"
        t.integer "connections", default: 0, null: false
        t.datetime "created_at", null: false
        t.string "involvement", default: "mentions"
        t.integer "room_id", null: false
        t.datetime "unread_at"
        t.datetime "updated_at", null: false
        t.integer "user_id", null: false
        t.index ["room_id", "created_at"], name: "index_memberships_on_room_id_and_created_at"
        t.index ["room_id", "user_id"], name: "index_memberships_on_room_id_and_user_id", unique: true
        t.index ["room_id"], name: "index_memberships_on_room_id"
        t.index ["user_id"], name: "index_memberships_on_user_id"
      end

      create_table "messages", force: :cascade do |t|
        t.string "client_message_id", null: false
        t.datetime "created_at", null: false
        t.integer "creator_id", null: false
        t.integer "room_id", null: false
        t.datetime "updated_at", null: false
        t.index ["creator_id"], name: "index_messages_on_creator_id"
        t.index ["room_id"], name: "index_messages_on_room_id"
      end

      create_table "push_subscriptions", force: :cascade do |t|
        t.string "auth_key"
        t.datetime "created_at", null: false
        t.string "endpoint"
        t.string "p256dh_key"
        t.datetime "updated_at", null: false
        t.string "user_agent"
        t.integer "user_id", null: false
        t.index ["endpoint", "p256dh_key", "auth_key"], name: "idx_on_endpoint_p256dh_key_auth_key_7553014576"
        t.index ["user_id"], name: "index_push_subscriptions_on_user_id"
      end

      create_table "rooms", force: :cascade do |t|
        t.datetime "created_at", null: false
        t.bigint "creator_id", null: false
        t.string "name"
        t.string "type", null: false
        t.datetime "updated_at", null: false
      end

      create_table "searches", force: :cascade do |t|
        t.datetime "created_at", null: false
        t.string "query", null: false
        t.datetime "updated_at", null: false
        t.integer "user_id", null: false
        t.index ["user_id"], name: "index_searches_on_user_id"
      end

      create_table "sessions", force: :cascade do |t|
        t.datetime "created_at", null: false
        t.string "ip_address"
        t.datetime "last_active_at", null: false
        t.string "token", null: false
        t.datetime "updated_at", null: false
        t.string "user_agent"
        t.integer "user_id", null: false
        t.index ["token"], name: "index_sessions_on_token", unique: true
        t.index ["user_id"], name: "index_sessions_on_user_id"
      end

      create_table "users", force: :cascade do |t|
        t.text "bio"
        t.string "bot_token"
        t.datetime "created_at", null: false
        t.string "email_address"
        t.string "name", null: false
        t.string "password_digest"
        t.integer "role", default: 0, null: false
        t.integer "status", default: 0, null: false
        t.datetime "updated_at", null: false
        t.index ["bot_token"], name: "index_users_on_bot_token", unique: true
        t.index ["email_address"], name: "index_users_on_email_address", unique: true
      end

      create_table "webhooks", force: :cascade do |t|
        t.datetime "created_at", null: false
        t.datetime "updated_at", null: false
        t.string "url"
        t.integer "user_id", null: false
        t.index ["user_id"], name: "index_webhooks_on_user_id"
      end

      add_foreign_key "active_storage_attachments", "active_storage_blobs", column: "blob_id"
      add_foreign_key "active_storage_variant_records", "active_storage_blobs", column: "blob_id"
      add_foreign_key "bans", "users"
      add_foreign_key "boosts", "messages"
      add_foreign_key "messages", "rooms"
      add_foreign_key "messages", "users", column: "creator_id"
      add_foreign_key "push_subscriptions", "users"
      add_foreign_key "searches", "users"
      add_foreign_key "sessions", "users"
      add_foreign_key "webhooks", "users"

      create_virtual_table "message_search_index", "fts5", ["body", "tokenize=porter"]
    end
  RB

  def cargo_available?
    @cargo_available = system("cargo", "--version", out: File::NULL, err: File::NULL) if @cargo_available.nil?
    @cargo_available
  end

  def run_cli(*args, chdir: ROOT)
    Open3.capture3(RbConfig.ruby, EXE, *args, chdir: chdir)
  end

  def free_port
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    server.close
    port
  end

  def write_tree_app(dir, app_src:, schema_rb: nil, schema_rbst: nil, model_src: nil)
    FileUtils.mkdir_p(File.join(dir, "config"))
    FileUtils.mkdir_p(File.join(dir, "db"))
    FileUtils.mkdir_p(File.join(dir, "app", "models")) if model_src
    app = File.join(dir, "config", "application.rbst")
    File.write(app, app_src)
    File.write(File.join(dir, "db", "schema.rb"), schema_rb) if schema_rb
    File.write(File.join(dir, "db", "schema.rbst"), schema_rbst) if schema_rbst
    File.write(File.join(dir, "app", "models", "room.rbst"), model_src) if model_src
    app
  end

  # --- Fast Pure-Ruby Tests ---

  def test_flat_app_with_schema_rb
    Dir.mktmpdir("schema_rb_flat") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      schema_path = File.join(dir, "db", "schema.rb")
      File.write(schema_path, ROOMS_SCHEMA_RB)

      app = File.join(dir, "app.rbst")
      File.write(app, <<~RUBY)
        server "flat_schema", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "flat.sqlite3"
        schema "db/schema.rb"

        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"

        get "/rooms/count" do
          text(count_rooms.to_s)
        end
      RUBY

      ir = AxumDsl.read(app)
      assert_equal %w[users rooms], ir["tables"].map { |t| t["name"] }
      reg = AxumDsl::Db::Schema.from_ir(ir["tables"])
      assert reg.table?("users")
      assert reg.table?("rooms")
      assert_equal true, reg.column("rooms", "name")[:optional]
      assert_equal false, reg.column("rooms", "kind")[:optional]
      assert_equal "i64", reg.column("rooms", "creator_id")[:type]
      assert_includes ir["schema_sql"], 'CREATE TABLE IF NOT EXISTS "rooms"'
      assert_includes ir["schema_sql"], 'CREATE UNIQUE INDEX IF NOT EXISTS "index_users_on_email"'
      assert_includes ir["schema_sql"], 'CREATE VIRTUAL TABLE IF NOT EXISTS "room_search_index" USING fts5'
      assert_includes ir["inputs"], File.realpath(schema_path)
      assert_equal "db/schema.rb", ir["schema"]["path"]
      assert_equal "20251212154340", ir["schema"]["version"]

      emitted = AxumDsl::Emit.files(ir, app)
      assert_includes emitted["src/main.rs"], "const DB_SCHEMA_SQL: &str ="
      assert_includes emitted["src/main.rs"], "__tx.execute_batch(DB_SCHEMA_SQL)"
    end
  end

  def test_tree_app_autoloads_db_schema_rb_for_models_relations_and_type_graph
    Dir.mktmpdir("schema_rb_tree") do |dir|
      app = write_tree_app(
        dir,
        schema_rb: ROOMS_SCHEMA_RB,
        model_src: <<~RUBY,
          model :Room, table: :rooms do
            query :list_rooms, args: {}, returns: list(:RoomRow) do
              select(:id, :name, :kind, :creator_id).order(id: :asc)
            end

            query :find_room, args: { id: :i64 }, returns: :RoomRow? do
              where(id: arg(:id)).select(:id, :name, :kind, :creator_id)
            end

            query :create_room, args: { name: :string, kind: :string, creator_id: :i64 }, returns: :i64 do
              insert!(name: arg(:name), kind: arg(:kind), creator_id: arg(:creator_id), created_at: "2025-01-01", updated_at: "2025-01-01", returning: :id)
            end

            execute :rename_room, args: { id: :i64, name: :string } do
              where(id: arg(:id)).update(name: arg(:name))
            end

            execute :delete_room, args: { id: :i64 } do
              where(id: arg(:id)).destroy
            end
          end
        RUBY
        app_src: <<~RUBY
          server "tree_schema", version: "0.1.0"
          set :port, 8080
          database :sqlite, path: "tree.sqlite3"

          params :RoomCreate do
            field :name, :string
            field :kind, :string
            field :creator_id, :i64
          end

          params :RoomRename do
            field :id, :i64, in: :path
            field :name, :string
          end

          params :RoomId do
            field :id, :i64, in: :path
          end

          get "/rooms" do
            json(list_rooms)
          end

          get "/rooms/:id", params: :RoomId do
            r = find_room(id: params[:id])
            return render(plain: "missing", status: :not_found) if r.nil?
            json(r)
          end

          post "/rooms", params: :RoomCreate do
            id = create_room(name: params[:name], kind: params[:kind], creator_id: params[:creator_id])
            json(id)
          end

          patch "/rooms/:id", params: :RoomRename do
            rename_room(id: params[:id], name: params[:name])
            text("ok")
          end

          delete "/rooms/:id", params: :RoomId do
            delete_room(id: params[:id])
            text("deleted")
          end
        RUBY
      )

      graph = AxumDsl::TypeGraph.new
      ir = AxumDsl.read(app, graph: graph)
      assert_equal "db/schema.rb", ir["schema"]["path"]
      assert ir["records"].any? { |r| r["name"] == "RoomRow" }, "expected derived RoomRow record"
      assert graph.nodes.key?("column:rooms.name"), "expected TypeGraph node for column:rooms.name"
      assert_equal "string", graph.nodes["column:rooms.name"].type
      assert_equal File.realpath(File.join(dir, "db", "schema.rb")), graph.nodes["column:rooms.name"].file
      assert_includes ir["inputs"], File.realpath(File.join(dir, "db", "schema.rb"))
    end
  end

  def test_tree_app_explicit_schema_does_not_double_load
    Dir.mktmpdir("schema_rb_explicit_tree") do |dir|
      app = write_tree_app(
        dir,
        schema_rb: ROOMS_SCHEMA_RB,
        app_src: <<~RUBY
          server "explicit_tree", version: "0.1.0"
          set :port, 8080
          database :sqlite, path: "tree.sqlite3"
          schema "db/schema.rb"

          query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"

          get "/rooms" do
            text(count_rooms.to_s)
          end
        RUBY
      )

      ir = AxumDsl.read(app)
      assert_equal %w[users rooms], ir["tables"].map { |t| t["name"] }
      assert_equal 1, ir["inputs"].count(File.realpath(File.join(dir, "db", "schema.rb")))
    end
  end

  def test_tree_app_refuses_both_schema_rb_and_schema_rbst_and_keeps_legacy_rbst
    Dir.mktmpdir("schema_rb_both") do |dir|
      rbst = <<~RUBY
        fragment do
          table :rooms do
            field :id, :i64
            field :name, :string, optional: true
          end
        end
      RUBY

      app = write_tree_app(
        dir,
        schema_rb: ROOMS_SCHEMA_RB,
        schema_rbst: rbst,
        app_src: <<~RUBY
          server "both", version: "0.1.0"
          set :port, 8080
          database :sqlite, path: "both.sqlite3"
          query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
          get "/" do text(count_rooms.to_s) end
        RUBY
      )
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(app) }
      assert_includes err.message, "found both db/schema.rb and db/schema.rbst"

      # Remove db/schema.rb, keep db/schema.rbst + explicit schema "db/alt_schema.rb"
      File.delete(File.join(dir, "db", "schema.rb"))
      File.write(File.join(dir, "db", "alt_schema.rb"), ROOMS_SCHEMA_RB)
      File.write(app, <<~RUBY)
        server "both_explicit", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "both.sqlite3"
        schema "db/alt_schema.rb"
        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
        get "/" do text(count_rooms.to_s) end
      RUBY
      err2 = assert_raises(AxumDsl::CompileError) { AxumDsl.read(app) }
      assert_includes err2.message, "cannot use both `schema` and db/schema.rbst"

      # Legacy db/schema.rbst alone continues working identically
      File.write(app, <<~RUBY)
        server "legacy", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "legacy.sqlite3"
        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
        get "/" do text(count_rooms.to_s) end
      RUBY
      ir = AxumDsl.read(app)
      assert_equal ["rooms"], ir["tables"].map { |t| t["name"] }
      assert_nil ir["schema"]
      assert_nil ir["schema_sql"]
    end
  end

  def test_record_not_unique_detection_from_schema_rb_only
    Dir.mktmpdir("schema_rb_unique") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      File.write(File.join(dir, "db", "schema.rb"), ROOMS_SCHEMA_RB)

      app = File.join(dir, "app.rbst")
      File.write(app, <<~RUBY)
        server "uniq_app", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "uniq.sqlite3"
        schema "db/schema.rb"

        params :NewUser do
          field :email, :string
          field :name, :string
        end

        execute :insert_user, args: { email: :string, name: :string },
                sql: "INSERT INTO users (email, name, created_at, updated_at) VALUES (:email, :name, '2025-01-01', '2025-01-01')"

        post "/users", params: :NewUser do
          begin
            insert_user(email: params[:email], name: params[:name])
            text("ok", status: :created)
          rescue ActiveRecord::RecordNotUnique
            text("taken", status: 409)
          end
        end
      RUBY

      ir = AxumDsl.read(app)
      q = ir["queries"].find { |x| x["name"] == "insert_user" }
      mig_sql = AxumDsl::Lsp::AxumSource.migration_sql(ir)
      assert_includes mig_sql, 'CREATE UNIQUE INDEX IF NOT EXISTS "index_users_on_email"'
      assert_includes AxumDsl::Lsp::AxumSource.statement_raises(q, mig_sql), "RecordNotUnique"
    end
  end

  def test_coexistence_with_migrations_applies_schema_before_migrations
    Dir.mktmpdir("schema_rb_coexist") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db", "migrate"))
      File.write(File.join(dir, "db", "schema.rb"), ROOMS_SCHEMA_RB)
      File.write(File.join(dir, "db", "migrate", "001_room_trigger.sql"), <<~SQL)
        CREATE INDEX IF NOT EXISTS idx_rooms_kind ON rooms (kind);
      SQL

      app = File.join(dir, "app.rbst")
      File.write(app, <<~RUBY)
        server "coexist", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "coexist.sqlite3"
        schema "db/schema.rb"
        migrations "db/migrate"

        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"

        get "/" do
          text(count_rooms.to_s)
        end
      RUBY

      ir = AxumDsl.read(app)
      rs = AxumDsl::Emit.files(ir, app)["src/main.rs"]
      assert_includes rs, "const DB_SCHEMA_SQL: &str ="
      assert_includes rs, "const DB_MIGRATIONS:"
      schema_pos = rs.index("__tx.execute_batch(DB_SCHEMA_SQL)")
      mig_pos = rs.index("for &(__file, __sha, __sql) in DB_MIGRATIONS")
      assert schema_pos && mig_pos && schema_pos < mig_pos, "expected DB_SCHEMA_SQL to execute before DB_MIGRATIONS"
    end
  end

  def test_schema_declaration_order_independent_of_database
    Dir.mktmpdir("schema_rb_order") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      File.write(File.join(dir, "db", "schema.rb"), ROOMS_SCHEMA_RB)

      before_app = File.join(dir, "before.rbst")
      File.write(before_app, <<~RUBY)
        server "order_test", version: "0.1.0"
        set :port, 8080
        schema "db/schema.rb"
        database :sqlite, path: "order.sqlite3"
        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
        get "/" do text(count_rooms.to_s) end
      RUBY

      after_app = File.join(dir, "after.rbst")
      File.write(after_app, <<~RUBY)
        server "order_test", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "order.sqlite3"
        schema "db/schema.rb"
        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
        get "/" do text(count_rooms.to_s) end
      RUBY

      ir_before = AxumDsl.read(before_app)
      ir_after = AxumDsl.read(after_app)
      assert_equal ir_before["schema_sql"], ir_after["schema_sql"]
      assert_equal ir_before["tables"].map { |t| t["name"] }, ir_after["tables"].map { |t| t["name"] }
    end
  end

  def test_explicit_schema_without_database_refused_while_autoload_without_database_allowed
    Dir.mktmpdir("schema_rb_nodb") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      File.write(File.join(dir, "db", "schema.rb"), ROOMS_SCHEMA_RB)

      explicit = File.join(dir, "explicit.rbst")
      File.write(explicit, <<~RUBY)
        server "nodb", version: "0.1.0"
        set :port, 8080
        schema "db/schema.rb"
        get "/" do text("ok") end
      RUBY
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(explicit) }
      assert_includes err.message, "`schema` needs a database"

      tree_app = write_tree_app(
        dir,
        schema_rb: ROOMS_SCHEMA_RB,
        app_src: <<~RUBY
          server "tree_nodb", version: "0.1.0"
          set :port, 8080
          get "/" do text("ok") end
        RUBY
      )
      ir = AxumDsl.read(tree_app)
      assert_equal %w[users rooms], ir["tables"].map { |t| t["name"] }
      assert_nil ir["schema_sql"]
    end
  end

  def test_duplicate_table_before_schema_and_autoload_symlink_escape_refused
    Dir.mktmpdir("schema_rb_sec") do |dir|
      FileUtils.mkdir_p(File.join(dir, "db"))
      File.write(File.join(dir, "db", "schema.rb"), ROOMS_SCHEMA_RB)

      # table declared BEFORE schema "db/schema.rb" is refused
      dup_app = File.join(dir, "dup_before.rbst")
      File.write(dup_app, <<~RUBY)
        server "dup_before", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "dup.sqlite3"
        table :rooms do
          field :id, :i64
          field :name, :string
        end
        schema "db/schema.rb"
        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
        get "/" do text(count_rooms.to_s) end
      RUBY
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(dup_app) }
      assert_includes err.message, "duplicate table `rooms`"

      # symlink escaping app root for autoloaded db/schema.rb is refused
      outside = File.join(dir, "outside.rb")
      File.write(outside, ROOMS_SCHEMA_RB)
      app_dir = File.join(dir, "escaped_tree")
      FileUtils.mkdir_p(File.join(app_dir, "config"))
      FileUtils.mkdir_p(File.join(app_dir, "db"))
      File.symlink(outside, File.join(app_dir, "db", "schema.rb"))
      app = File.join(app_dir, "config", "application.rbst")
      File.write(app, <<~RUBY)
        server "escaped", version: "0.1.0"
        set :port, 8080
        database :sqlite, path: "escaped.sqlite3"
        query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
        get "/" do text(count_rooms.to_s) end
      RUBY
      err2 = assert_raises(AxumDsl::CompileError) { AxumDsl.read(app) }
      assert_includes err2.message, "schema file must stay inside"
    end
  end

  # --- Cargo Integration Tests (gated behind AXUM_CARGO=1) ---

  def test_cargo_schema_check_single_crate_and_workspace_and_catches_bad_column
    skip "set AXUM_CARGO=1 to run Cargo schema.rb integration tests" unless ENV["AXUM_CARGO"] == "1"
    skip "cargo not available" unless cargo_available?

    Dir.mktmpdir("schema_rb_cargo_sc") do |dir|
      app = write_tree_app(
        dir,
        schema_rb: ROOMS_SCHEMA_RB,
        model_src: <<~RUBY,
          fragment do
          model :User, table: :users do
            query :create_user, args: { email: :string, name: :string }, returns: :i64 do
              insert!(email: arg(:email), name: arg(:name), created_at: "2025-01-01", updated_at: "2025-01-01", returning: :id)
            end
          end

          model :Room, table: :rooms do
            query :list_rooms, args: {}, returns: list(:RoomRow) do
              select(:id, :name, :kind, :creator_id).order(id: :asc)
            end

            query :create_room, args: { name: :string, kind: :string, creator_id: :i64 }, returns: :i64 do
              insert!(name: arg(:name), kind: arg(:kind), creator_id: arg(:creator_id), created_at: "2025-01-01", updated_at: "2025-01-01", returning: :id)
            end
          end
          end
        RUBY
        app_src: <<~RUBY
          server "schema_rb_sc", version: "0.1.0"
          set :port, 8098
          set :rust, :none
          database :sqlite, path: "sc.sqlite3", env: "DATABASE_PATH"

          query :search_rooms, args: { q: :string }, returns: :i64,
                sql: "SELECT COUNT(*) FROM room_search_index WHERE room_search_index MATCH :q"

          params :NewUser do
            field :email, :string
            field :name, :string
          end

          params :NewRoom do
            field :name, :string
            field :kind, :string
            field :creator_id, :i64
          end

          params :SearchQ do
            field :q, :string, in: :query
          end

          get "/rooms" do
            json(list_rooms)
          end

          get "/search", params: :SearchQ do
            text(search_rooms(q: params[:q]).to_s)
          end

          post "/users", params: :NewUser do
            begin
              id = create_user(email: params[:email], name: params[:name])
              json(id)
            rescue ActiveRecord::RecordNotUnique
              text("taken", status: 409)
            end
          end

          post "/rooms", params: :NewRoom do
            json(create_room(name: params[:name], kind: params[:kind], creator_id: params[:creator_id]))
          end
        RUBY
      )

      # Single-crate mode
      out_single = File.join(dir, "out_single")
      so, se, st = run_cli("schema-check", app, "-o", out_single)
      assert st.success?, "single-crate schema-check failed:\n#{so}\n#{se}"
      assert_includes so, "schema-check: ok"

      # Workspace mode
      out_ws = File.join(dir, "out_ws")
      wo, we, wst = run_cli("schema-check", "--workspace", app, "-o", out_ws)
      assert wst.success?, "workspace schema-check failed:\n#{wo}\n#{we}"
      assert_includes wo, "schema-check: ok"

      # Verify --schema-check catches a nonexistent column with exit status 2
      bad_app = File.join(dir, "bad_col.rbst")
      File.write(bad_app, <<~RUBY)
        server "bad_col_app", version: "0.1.0"
        set :port, 8099
        set :rust, :none
        database :sqlite, path: "bad.sqlite3"
        schema "db/schema.rb"

        query :broken, args: {}, returns: :i64, sql: "SELECT nonexistent_col FROM rooms"

        get "/" do
          text(broken.to_s)
        end
      RUBY
      out_bad = File.join(dir, "out_bad")
      _bo, be, bst = run_cli("schema-check", bad_app, "-o", out_bad)
      assert_equal 2, bst.exitstatus, "expected schema-check to fail with exit 2:\n#{be}"
      assert_includes be, "nonexistent_col"
    end
  end

  def test_cargo_live_sqlite_startup_restart_idempotency_and_console
    skip "set AXUM_CARGO=1 to run Cargo schema.rb integration tests" unless ENV["AXUM_CARGO"] == "1"
    skip "cargo not available" unless cargo_available?

    Dir.mktmpdir("schema_rb_live") do |dir|
      app = write_tree_app(
        dir,
        schema_rb: ROOMS_SCHEMA_RB,
        model_src: <<~RUBY,
          model :User, table: :users do
            query :list_users, args: {}, returns: list(:UserRow) do
              select(:id, :email, :name).order(id: :asc)
            end

            query :create_user, args: { email: :string, name: :string }, returns: :i64 do
              insert!(email: arg(:email), name: arg(:name), created_at: "2025-01-01", updated_at: "2025-01-01", returning: :id)
            end
          end
        RUBY
        app_src: <<~RUBY
          server "schema_rb_live", version: "0.1.0"
          set :port, 8096
          set :rust, :none
          database :sqlite, path: "live.sqlite3", env: "DATABASE_PATH"

          params :NewUser do
            field :email, :string
            field :name, :string
          end

          get "/up" do
            text("ok")
          end

          get "/users" do
            json(list_users)
          end

          post "/users", params: :NewUser do
            id = create_user(email: params[:email], name: params[:name])
            json(id)
          end
        RUBY
      )

      out = File.join(dir, "out")
      _o, e, st = run_cli("build", app, "-o", out)
      assert st.success?, "build failed:\n#{e}"

      target_dir = ENV["CARGO_TARGET_DIR"] || File.join(out, "target")
      bin = File.join(target_dir, "debug", "schema_rb_live")
      assert File.executable?(bin), "expected compiled binary at #{bin}"

      db_file = File.join(dir, "live.sqlite3")
      start_and_wait = lambda do |port|
        pid = Process.spawn(
          { "PORT" => port.to_s, "DATABASE_PATH" => db_file },
          bin,
          out: File::NULL,
          err: File::NULL
        )
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10.0
        loop do
          begin
            res = Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/up"))
            break if res.code == "200"
          rescue Errno::ECONNREFUSED, Errno::EADDRNOTAVAIL, Net::ReadTimeout
            # keep polling until ready
          end
          raise "server did not become ready on port #{port}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep 0.05
        end
        pid
      end

      # First boot: creates DB from db/schema.rb DDL and inserts one user
      port1 = free_port
      pid1 = start_and_wait.call(port1)
      begin
        assert File.file?(db_file), "expected SQLite DB file to be created at #{db_file}"
        req = Net::HTTP::Post.new("/users", "Content-Type" => "application/json")
        req.body = JSON.generate(email: "ada@example.com", name: "Ada")
        res = Net::HTTP.start("127.0.0.1", port1) { |http| http.request(req) }
        assert_equal "200", res.code, res.body
      ensure
        Process.kill("TERM", pid1)
        Process.wait(pid1)
      end

      # Second boot against the SAME DB file: DDL must be idempotent and preserve existing rows
      port2 = free_port
      pid2 = start_and_wait.call(port2)
      begin
        res = Net::HTTP.get_response(URI("http://127.0.0.1:#{port2}/users"))
        assert_equal "200", res.code, res.body
        users = JSON.parse(res.body)
        assert_equal 1, users.size
        assert_equal "ada@example.com", users[0]["email"]
      ensure
        Process.kill("TERM", pid2)
        Process.wait(pid2)
      end

      # --console check against the DB file
      console_in = JSON.generate(stmt: "list_users", args: {}) + "\n"
      cout, cerr, cst = Open3.capture3(bin, "--console", db_file, stdin_data: console_in)
      assert cst.success?, "--console failed:\n#{cout}\n#{cerr}"
      lines = cout.lines.map { |l| JSON.parse(l) }
      assert_equal true, lines[0]["ready"]
      assert_equal [["1", "ada@example.com", "Ada"]], lines[1]["rows"].map { |r| r.map(&:to_s) }
    end
  end

  def test_cargo_campfire_15_table_schema_passes_schema_check
    skip "set AXUM_CARGO=1 to run Cargo schema.rb integration tests" unless ENV["AXUM_CARGO"] == "1"
    skip "cargo not available" unless cargo_available?

    Dir.mktmpdir("schema_rb_campfire") do |dir|
      app = write_tree_app(
        dir,
        schema_rb: CAMPFIRE_SCHEMA_RB,
        app_src: <<~'RUBY'
          server "campfire_schema_sc", version: "0.1.0"
          set :port, 8095
          set :rust, :none
          database :sqlite, path: "campfire.sqlite3"

          query :count_users, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM users"
          query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"
          query :count_messages, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM messages"
          query :count_fts, args: { q: :string }, returns: :i64,
                sql: "SELECT COUNT(*) FROM message_search_index WHERE message_search_index MATCH :q"

          get "/stats" do
            text("#{count_users}:#{count_rooms}:#{count_messages}:#{count_fts(q: "hello")}")
          end
        RUBY
      )

      out = File.join(dir, "out")
      so, se, st = run_cli("schema-check", app, "-o", out)
      assert st.success?, "Campfire 15-table schema-check failed:\n#{so}\n#{se}"
      assert_includes so, "schema-check: ok, 4 statement(s) prepared"
    end
  end
end
