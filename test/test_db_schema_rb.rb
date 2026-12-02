# frozen_string_literal: true

# Static Prism parser and SQLite DDL generator for Rails `db/schema.rb` (RR1 Slice 1).
# Pure Ruby unit tests; no Cargo and no HTTP.
#
#   ruby -Ilib -Itest test/test_db_schema_rb.rb
require "minitest/autorun"
require "axum_dsl"
require "axum_dsl/db/schema_rb"

class TestDbSchemaRb < Minitest::Test
  SchemaRb = AxumDsl::Db::SchemaRb

  CAMPFIRE_SCHEMA_FIXTURE = <<~'RB'
# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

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

  # Virtual tables defined in this database.
  # Note that virtual tables may not work with other database engines. Be careful if changing database.
  create_virtual_table "message_search_index", "fts5", ["body", "tokenize=porter"]
end
  RB

  def test_minimal_bracketed_and_unbracketed_schema_wrappers
    bracketed = <<~RB
      ActiveRecord::Schema[8.2].define(version: 2025_12_12_154340) do
        create_table "widgets", force: :cascade do |t|
          t.string "name", null: false
        end
      end
    RB

    ir = SchemaRb.parse(bracketed, path: "db/schema.rb")
    assert ir.frozen?
    assert ir["tables"].frozen?
    assert ir["tables"].first["columns"].first.frozen?
    assert_equal "db/schema.rb", ir["path"]
    assert_equal "20251212154340", ir["version"]
    assert_equal 1, ir["tables"].length
    tbl = ir["tables"].first
    assert_equal "widgets", tbl["name"]
    assert_equal true, tbl["id"]
    assert_equal "id", tbl["primary_key"]
    assert_equal %w[id name], tbl["columns"].map { |c| c["name"] }
    assert_equal true, tbl["columns"].first["primary_key"]
    assert_equal true, tbl["columns"].first["auto_increment"]

    unbracketed = <<~RB
      ActiveRecord::Schema.define(version: "2025_01_01") do
        create_table :items
      end
    RB

    ir2 = SchemaRb.parse(unbracketed)
    assert_equal "2025_01_01", ir2["version"]
    assert_equal %w[items], ir2["tables"].map { |t| t["name"] }
    assert_equal %w[id], ir2["tables"].first["columns"].map { |c| c["name"] }
  end

  def test_all_column_types_timestamps_references_and_id_variants
    src = <<~RB
      ActiveRecord::Schema[8.1].define do
        create_table "all_types" do |t|
          t.string "s", limit: 32, null: false
          t.text "txt"
          t.integer "i", default: -7, null: false
          t.bigint "bi"
          t.float "fl", default: -0.5
          t.decimal "dec", precision: 10, scale: 2
          t.boolean "flag", default: true, null: false
          t.boolean "off", default: false
          t.datetime "dt"
          t.timestamp "ts", precision: 3
          t.date "d"
          t.time "tm"
          t.json "j"
          t.jsonb "jb"
          t.binary "bin"
          t.uuid "u"
          t.column "custom_str", :string, default: "it's ok", null: false
          t.timestamps
        end

        create_table "posts", id: :bigint do |t|
          t.references :author, null: false, foreign_key: true
          t.belongs_to :category, type: :integer, index: false, foreign_key: { to_table: :topics, on_delete: :nullify }
          t.references :subject, polymorphic: true, null: false, foreign_key: true, index: { name: "idx_posts_subject", unique: true }
          t.timestamps null: true
        end

        create_table "kv", id: :string, primary_key: :code do |t|
          t.string "val", unique: true
        end

        create_table "slugs", id: false do |t|
          t.string "slug", primary_key: true
          t.string "label", default: ""
        end

        create_table "join_rows", id: false do |t|
          t.integer "left_id", null: false
          t.integer "right_id", null: false
          t.index [:left_id, :right_id], unique: true
        end
      end
    RB

    ir = SchemaRb.parse(src)
    all_t = ir["tables"].find { |t| t["name"] == "all_types" }
    by_name = all_t["columns"].each_with_object({}) { |c, h| h[c["name"]] = c }

    assert_equal "string", by_name["s"]["type"]
    assert_equal 32, by_name["s"]["limit"]
    assert_equal false, by_name["s"]["optional"]
    assert_equal "string", by_name["txt"]["type"]
    assert_equal true, by_name["txt"]["optional"]
    assert_equal "i64", by_name["i"]["type"]
    assert_equal(-7, by_name["i"]["default"])
    assert_equal "i64", by_name["bi"]["type"]
    assert_equal "f64", by_name["fl"]["type"]
    assert_equal(-0.5, by_name["fl"]["default"])
    assert_equal "f64", by_name["dec"]["type"]
    assert_equal 10, by_name["dec"]["precision"]
    assert_equal 2, by_name["dec"]["scale"]
    assert_equal "bool", by_name["flag"]["type"]
    assert_equal true, by_name["flag"]["default"]
    assert_equal false, by_name["off"]["default"]
    %w[dt ts d tm j jb bin u custom_str created_at updated_at].each do |cname|
      assert_equal "string", by_name[cname]["type"], "expected string type for #{cname}"
    end
    assert_equal "it's ok", by_name["custom_str"]["default"]
    assert_equal false, by_name["created_at"]["optional"]
    assert_equal false, by_name["updated_at"]["optional"]

    posts = ir["tables"].find { |t| t["name"] == "posts" }
    pcols = posts["columns"].each_with_object({}) { |c, h| h[c["name"]] = c }
    assert_equal "bigint", pcols["id"]["kind"]
    assert_equal true, pcols["id"]["auto_increment"]
    assert_equal "bigint", pcols["author_id"]["kind"]
    assert_equal false, pcols["author_id"]["optional"]
    assert_equal "integer", pcols["category_id"]["kind"]
    assert_equal "string", pcols["subject_type"]["kind"]
    assert_equal "bigint", pcols["subject_id"]["kind"]
    assert_equal true, pcols["created_at"]["optional"]

    assert_equal 2, posts["indexes"].length
    assert_equal ["author_id"], posts["indexes"][0]["columns"]
    assert_equal %w[subject_type subject_id], posts["indexes"][1]["columns"]
    assert_equal "idx_posts_subject", posts["indexes"][1]["name"]
    assert_equal true, posts["indexes"][1]["unique"]

    # polymorphic reference does not emit a foreign key
    assert_equal 2, ir["foreign_keys"].length
    assert_equal "authors", ir["foreign_keys"][0]["to_table"]
    assert_equal "author_id", ir["foreign_keys"][0]["column"]
    assert_equal "topics", ir["foreign_keys"][1]["to_table"]
    assert_equal "nullify", ir["foreign_keys"][1]["on_delete"]

    kv = ir["tables"].find { |t| t["name"] == "kv" }
    assert_equal "code", kv["primary_key"]
    assert_equal "string", kv["columns"].first["kind"]
    assert_equal false, kv["columns"].first["auto_increment"]
    assert_equal 1, kv["indexes"].length
    assert_equal true, kv["indexes"].first["unique"]

    slugs = ir["tables"].find { |t| t["name"] == "slugs" }
    assert_equal false, slugs["id"]
    assert_equal "slug", slugs["primary_key"]
    assert_equal false, slugs["columns"].first["optional"]

    join_rows = ir["tables"].find { |t| t["name"] == "join_rows" }
    assert_equal false, join_rows["id"]
    assert_nil join_rows["primary_key"]
    assert_equal %w[left_id right_id], join_rows["columns"].map { |c| c["name"] }

    ddl = SchemaRb.to_ddl(ir, dialect: "sqlite")
    assert_includes ddl, '"s" varchar(32) NOT NULL'
    assert_includes ddl, '"i" integer DEFAULT -7 NOT NULL'
    assert_includes ddl, '"fl" real DEFAULT -0.5'
    assert_includes ddl, '"dec" decimal(10, 2)'
    assert_includes ddl, '"flag" boolean DEFAULT 1 NOT NULL'
    assert_includes ddl, '"off" boolean DEFAULT 0'
    assert_includes ddl, '"ts" datetime(3)'
    assert_includes ddl, %("custom_str" varchar DEFAULT 'it''s ok' NOT NULL)
    assert_includes ddl, '"code" varchar PRIMARY KEY NOT NULL'
    assert_includes ddl, '"slug" varchar PRIMARY KEY NOT NULL'
    assert_includes ddl, %("label" varchar DEFAULT '')
    assert_includes ddl, 'FOREIGN KEY ("category_id") REFERENCES "topics" ("id") ON DELETE SET NULL'
  end

  def test_indexes_foreign_keys_checks_and_virtual_tables
    src = <<~RB
      ActiveRecord::Schema[8.2].define do
        create_table "users" do |t|
          t.string "email", null: false
          t.integer "age", null: false
          t.index "email", unique: true, where: "email IS NOT NULL"
          t.check_constraint "age >= 0", name: "chk_age_nonneg"
        end

        create_table "categories" do |t|
          t.string "name", null: false
        end

        create_table "searches" do |t|
          t.string "q", null: false
        end

        create_table "bans" do |t|
          t.integer "user_id", null: false
          t.integer "admin_id", null: false
          t.integer "category_id"
          t.integer "search_id"
          t.index [:user_id, :admin_id], order: { user_id: :asc }
        end

        add_index "bans", ["user_id"], name: "idx_bans_user"
        add_foreign_key "bans", "users", on_delete: :cascade, on_update: :cascade
        add_foreign_key "bans", "users", column: "admin_id", name: "fk_bans_admin", on_delete: :restrict
        add_foreign_key "bans", "categories"
        add_foreign_key "bans", "searches"
        add_check_constraint "bans", "user_id != admin_id", name: "chk_bans_distinct"
        create_virtual_table "user_search", "fts5", ["email", "tokenize=porter"]
      end
    RB

    ir = SchemaRb.parse(src)
    assert_equal 4, ir["foreign_keys"].length
    assert_equal "user_id", ir["foreign_keys"][0]["column"]
    assert_equal "cascade", ir["foreign_keys"][0]["on_delete"]
    assert_equal "cascade", ir["foreign_keys"][0]["on_update"]
    assert_equal "admin_id", ir["foreign_keys"][1]["column"]
    assert_equal "fk_bans_admin", ir["foreign_keys"][1]["name"]
    assert_equal "restrict", ir["foreign_keys"][1]["on_delete"]
    assert_equal "category_id", ir["foreign_keys"][2]["column"]
    assert_equal "search_id", ir["foreign_keys"][3]["column"]

    ddl = SchemaRb.to_ddl(ir)
    assert_includes ddl, 'CREATE UNIQUE INDEX IF NOT EXISTS "index_users_on_email" ON "users" ("email") WHERE email IS NOT NULL;'
    assert_includes ddl, 'CONSTRAINT "chk_age_nonneg" CHECK (age >= 0)'
    assert_includes ddl, 'CONSTRAINT "chk_bans_distinct" CHECK (user_id != admin_id)'
    assert_includes ddl, 'CREATE INDEX IF NOT EXISTS "index_bans_on_user_id_and_admin_id" ON "bans" ("user_id", "admin_id");'
    assert_includes ddl, 'CREATE INDEX IF NOT EXISTS "idx_bans_user" ON "bans" ("user_id");'
    assert_includes ddl, 'FOREIGN KEY ("user_id") REFERENCES "users" ("id") ON DELETE CASCADE ON UPDATE CASCADE'
    assert_includes ddl, 'CONSTRAINT "fk_bans_admin" FOREIGN KEY ("admin_id") REFERENCES "users" ("id") ON DELETE RESTRICT'
    assert_includes ddl, 'FOREIGN KEY ("category_id") REFERENCES "categories" ("id")'
    assert_includes ddl, 'FOREIGN KEY ("search_id") REFERENCES "searches" ("id")'
    assert_includes ddl, 'CREATE VIRTUAL TABLE IF NOT EXISTS "user_search" USING fts5(email, tokenize=porter);'
  end

  def test_integrates_with_db_schema_and_db_unique
    src = <<~RB
      ActiveRecord::Schema[8.2].define do
        create_table "accounts" do |t|
          t.string "email", null: false
          t.string "bio"
          t.index ["email"], name: "index_accounts_on_email", unique: true
        end

        create_table "notes" do |t|
          t.string "body", null: false
        end
      end
    RB

    ir = SchemaRb.parse(src, path: "db/schema.rb")
    tables_ir = SchemaRb.to_tables_ir(ir)
    schema = AxumDsl::Db::Schema.from_ir(tables_ir)

    assert schema.table?("accounts")
    assert schema.table?("notes")
    assert_equal({ name: "id", type: "i64", optional: false }, schema.column("accounts", "id"))
    assert_equal({ name: "email", type: "string", optional: false }, schema.column("accounts", "email"))
    assert_equal({ name: "bio", type: "string", optional: true }, schema.column("accounts", "bio"))

    ddl = SchemaRb.to_ddl(ir)
    uniq = AxumDsl::Db::Unique.tables(ddl)
    assert_equal true, uniq["accounts"][:any]
    assert_includes uniq["accounts"][:columns], "email"
    assert_equal false, uniq["notes"][:any]

    assert AxumDsl::Db::Unique.risk?({ "sql" => "INSERT INTO accounts (email) VALUES (?)" }, ddl)
    refute AxumDsl::Db::Unique.risk?({ "sql" => "INSERT INTO notes (body) VALUES (?)" }, ddl)
    assert AxumDsl::Db::Unique.risk?({ "sql" => "UPDATE accounts SET email = ? WHERE id = ?" }, ddl)
    refute AxumDsl::Db::Unique.risk?({ "sql" => "UPDATE accounts SET bio = ? WHERE id = ?" }, ddl)
  end

  def test_parses_campfire_15_table_schema_fixture
    assert_campfire_schema!(CAMPFIRE_SCHEMA_FIXTURE)
  end

  def test_parses_real_once_campfire_schema_rb
    campfire_schema = File.expand_path("../../once-campfire/db/schema.rb", __dir__)
    skip "sibling once-campfire/db/schema.rb not present" unless File.file?(campfire_schema)

    assert_campfire_schema!(File.read(campfire_schema))
  end

  def test_refusals_and_unsupported_dialect
    cases = {
      syntax_error: "ActiveRecord::Schema[8.2].define do\n  create_table (\nend\n",
      stray_ruby: "puts 'hi'\nActiveRecord::Schema.define do\nend\n",
      empty_file: "   \n",
      unsupported_top_stmt: "ActiveRecord::Schema.define do\n  execute 'DROP TABLE users'\nend\n",
      unsupported_column_type: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.inet 'ip'\n  end\nend\n",
      unsupported_generic_col_type: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.column 'ip', :inet\n  end\nend\n",
      dynamic_default: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.datetime 'at', default: Time.now\n  end\nend\n",
      unknown_col_option: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.string 'a', bogus: 1\n  end\nend\n",
      duplicate_table: "ActiveRecord::Schema.define do\n  create_table 't'\n  create_table 't'\nend\n",
      duplicate_column: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.string 'a'\n    t.string 'a'\n  end\nend\n",
      duplicate_implicit_id: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.integer 'id'\n  end\nend\n",
      zero_columns: "ActiveRecord::Schema.define do\n  create_table 't', id: false do |t|\n  end\nend\n",
      unsafe_vtable: "ActiveRecord::Schema.define do\n  create_virtual_table 'x; DROP TABLE u', 'fts5', ['body']\nend\n",
      unsafe_vtable_arg: "ActiveRecord::Schema.define do\n  create_virtual_table 'search_idx', 'fts5', ['body; DROP TABLE u']\nend\n",
      unsafe_where_clause: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.string 'a'\n    t.index 'a', where: 'a IS NOT NULL; DROP TABLE u'\n  end\nend\n",
      unsafe_check_expr: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.integer 'a'\n    t.check_constraint 'a > 0); DROP TABLE u; --'\n  end\nend\n",
      polymorphic_dynamic_fk: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.references :subject, polymorphic: true, foreign_key: ENV['BAD']\n  end\nend\n",
      negative_limit: "ActiveRecord::Schema.define do\n  create_table 't' do |t|\n    t.string 'a', limit: -1\n  end\nend\n"
    }

    cases.each do |label, src|
      err = assert_raises(AxumDsl::CompileError, "expected CompileError for #{label}") do
        SchemaRb.parse(src, path: "db/schema.rb")
      end
      assert_match(/\Adb\/schema\.rb:\d+:\d+: /, err.message, "bad error format for #{label}: #{err.message}")
    end

    ir = SchemaRb.parse("ActiveRecord::Schema.define do\n  create_table 't'\nend\n")
    assert_raises(ArgumentError) { SchemaRb.to_ddl(ir, dialect: :oracle) }
  end

  def test_mysql_ddl_types_defaults_inline_indexes_fks_and_checks
    src = <<~RUBY
      ActiveRecord::Schema[8.0].define(version: 20260101000000) do
        create_table "users", id: :bigint do |t|
          t.string "email", limit: 191, null: false
          t.string "name", default: "a\\\\x'c", null: false
          t.text "bio", default: ""
          t.integer "role", default: 0, null: false
          t.bigint "points", default: 100
          t.float "rating", default: 1.5
          t.decimal "balance", precision: 12, scale: 2, default: 0
          t.boolean "active", default: true, null: false
          t.boolean "suspended", default: false, null: false
          t.datetime "last_seen_at", precision: 6
          t.date "birth_date"
          t.time "alarm_time"
          t.binary "avatar"
          t.json "prefs"
          t.uuid "public_id", null: false
          t.timestamps
          t.index ["email"], name: "idx_users_email", unique: true
          t.check_constraint "role >= 0", name: "chk_users_role"
        end

        create_table "notes", id: :integer do |t|
          t.bigint "user_id", null: false
          t.string "title", null: false
          t.index ["user_id", "title"]
        end

        create_table "tokens", id: :uuid do |t|
          t.string "secret", null: false
        end

        add_index "users", ["name", "active"], name: "idx_users_name_active"
        add_foreign_key "notes", "users", on_delete: :cascade, on_update: :restrict
      end
    RUBY

    ir = SchemaRb.parse(src, path: "db/schema.rb")
    ddl = SchemaRb.to_ddl(ir, dialect: :mysql)

    assert_includes ddl, "CREATE TABLE IF NOT EXISTS `users` ("
    assert_includes ddl, "  `id` BIGINT AUTO_INCREMENT PRIMARY KEY,"
    assert_includes ddl, "  `email` VARCHAR(191) NOT NULL,"
    assert_includes ddl, "  `name` VARCHAR(255) DEFAULT 'a\\\\x''c' NOT NULL,"
    assert_includes ddl, "  `bio` TEXT DEFAULT (''),"
    assert_includes ddl, "  `role` INT DEFAULT 0 NOT NULL,"
    assert_includes ddl, "  `points` BIGINT DEFAULT 100,"
    assert_includes ddl, "  `rating` DOUBLE DEFAULT 1.5,"
    assert_includes ddl, "  `balance` DECIMAL(12,2) DEFAULT 0,"
    assert_includes ddl, "  `active` TINYINT(1) DEFAULT 1 NOT NULL,"
    assert_includes ddl, "  `suspended` TINYINT(1) DEFAULT 0 NOT NULL,"
    assert_includes ddl, "  `last_seen_at` DATETIME(6),"
    assert_includes ddl, "  `birth_date` DATE,"
    assert_includes ddl, "  `alarm_time` TIME,"
    assert_includes ddl, "  `avatar` LONGBLOB,"
    assert_includes ddl, "  `prefs` JSON,"
    assert_includes ddl, "  `public_id` CHAR(36) NOT NULL,"
    # Inline indexes (both t.index and standalone add_index folded inline for idempotency)
    assert_includes ddl, "  UNIQUE KEY `idx_users_email` (`email`),"
    assert_includes ddl, "  KEY `idx_users_name_active` (`name`, `active`),"
    assert_includes ddl, "  CONSTRAINT `chk_users_role` CHECK (role >= 0)"
    assert_includes ddl, ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;"
    refute_includes ddl, "CREATE INDEX"
    refute_includes ddl, "CREATE UNIQUE INDEX"

    # Integer auto-increment PK and inline FK
    assert_includes ddl, "CREATE TABLE IF NOT EXISTS `notes` ("
    assert_includes ddl, "  `id` INT AUTO_INCREMENT PRIMARY KEY,"
    assert_includes ddl, "  KEY `index_notes_on_user_id_and_title` (`user_id`, `title`),"
    assert_includes ddl, "  FOREIGN KEY (`user_id`) REFERENCES `users` (`id`) ON DELETE CASCADE ON UPDATE RESTRICT"

    # Non-auto-increment UUID PK
    assert_includes ddl, "CREATE TABLE IF NOT EXISTS `tokens` ("
    assert_includes ddl, "  `id` CHAR(36) PRIMARY KEY,"

    # Db::Unique recognizes MySQL inline UNIQUE KEY and auto-increment PKs accurately
    uniq = AxumDsl::Db::Unique.tables(ddl)
    assert_equal true, uniq["users"][:any]
    assert_includes uniq["users"][:columns], "email"
    assert_equal false, uniq["notes"][:any]
    assert_equal true, uniq["tokens"][:any]
  end

  def test_mysql_ddl_refuses_virtual_tables_and_partial_indexes
    vtable_src = <<~RUBY
      ActiveRecord::Schema.define do
        create_table "messages" do |t|
          t.text "body"
        end
        create_virtual_table "messages_fts", "fts5", ["body"]
      end
    RUBY
    ir = SchemaRb.parse(vtable_src, path: "db/schema.rb")
    err = assert_raises(AxumDsl::CompileError) { SchemaRb.to_ddl(ir, dialect: :mysql) }
    assert_match(/SQLite-only.*:mysql/i, err.message)

    partial_src = <<~RUBY
      ActiveRecord::Schema.define do
        create_table "users" do |t|
          t.string "email"
          t.index ["email"], unique: true, where: "email IS NOT NULL"
        end
      end
    RUBY
    ir2 = SchemaRb.parse(partial_src, path: "db/schema.rb")
    err2 = assert_raises(AxumDsl::CompileError) { SchemaRb.to_ddl(ir2, dialect: :mysql) }
    assert_match(/partial index.*:mysql/i, err2.message)
  end

  private

  def assert_campfire_schema!(src)
    ir = SchemaRb.parse(src, path: "db/schema.rb")
    assert_equal "20251212154340", ir["version"]
    assert_equal 15, ir["tables"].length
    assert_equal 10, ir["foreign_keys"].length
    assert_equal 1, ir["virtual_tables"].length
    assert_equal "message_search_index", ir["virtual_tables"].first["name"]
    assert_equal "fts5", ir["virtual_tables"].first["using"]

    schema = AxumDsl::Db::Schema.from_ir(SchemaRb.to_tables_ir(ir))
    %w[accounts action_text_rich_texts active_storage_attachments active_storage_blobs
       active_storage_variant_records bans boosts memberships messages push_subscriptions
       rooms searches sessions users webhooks].each do |t|
      assert schema.table?(t), "expected table #{t}"
    end
    assert_equal({ name: "singleton_guard", type: "i64", optional: false }, schema.column("accounts", "singleton_guard"))
    assert_equal({ name: "bio", type: "string", optional: true }, schema.column("users", "bio"))
    assert_equal({ name: "creator_id", type: "i64", optional: false }, schema.column("rooms", "creator_id"))

    ddl = SchemaRb.to_ddl(ir, dialect: :sqlite)
    assert_includes ddl, 'CREATE TABLE IF NOT EXISTS "accounts"'
    assert_includes ddl, '"content" varchar(16) NOT NULL'
    assert_includes ddl, 'FOREIGN KEY ("user_id") REFERENCES "users" ("id")'
    assert_includes ddl, 'FOREIGN KEY ("creator_id") REFERENCES "users" ("id")'
    assert_includes ddl, 'FOREIGN KEY ("blob_id") REFERENCES "active_storage_blobs" ("id")'
    assert_includes ddl, 'CREATE VIRTUAL TABLE IF NOT EXISTS "message_search_index" USING fts5(body, tokenize=porter);'

    uniq = AxumDsl::Db::Unique.tables(ddl)
    assert_equal true, uniq["accounts"][:any]
    assert_equal true, uniq["users"][:any]
    assert_equal true, uniq["memberships"][:any]
    assert_equal true, uniq["sessions"][:any]
    assert_equal false, uniq["messages"][:any]
    assert_equal false, uniq["rooms"][:any]
  end
end
