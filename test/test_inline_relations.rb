# frozen_string_literal: true

# Inline RRecord relation chains & CRUD in route/controller/filter/current/later/transaction bodies
# (docs/database.md, "Inline relation chains"). Compiles inline chains rooted at declared models into
# normal srv["queries"] prepared statements with static argument extraction, deduplication, derived
# records, SQLite & MySQL dialects, and dead-code pruning.
#
#   ruby -Ilib -Itest test/test_inline_relations.rb
#   AXUM_CARGO=1 ruby -Ilib -Itest test/test_inline_relations.rb
require "minitest/autorun"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require "axum_dsl"

class TestInlineRelations < Minitest::Test
  EXE = File.expand_path("../exe/axum_dsl", __dir__)

  HEAD = <<~RB
    server "inline_rel", version: "0.1.0"
    set :port, 8080
    database :sqlite, path: "x.db"
    table :users do
      field :id, :i64
      field :name, :string
      field :role, :i64
      field :password_digest, :string, optional: true
    end
    table :rooms do
      field :id, :i64
      field :name, :string, optional: true
      field :kind, :string
      field :archived, :bool
      field :creator_id, :i64
      field :created_at, :time
      field :updated_at, :time
    end
    table :messages do
      field :id, :i64
      field :room_id, :i64
      field :body, :string
    end
    table :tags do
      field :room_id, :i64
      field :label, :string
    end
    model :User, table: :users do
      enum :role, { member: 0, admin: 1 }
      has_secure_password
    end
    model :Room, table: :rooms do
      belongs_to :creator, model: :User
      has_many :messages, model: :Message, dependent: :delete_all
      scope :open_rooms, -> { where(archived: false) }
      scope :by_kind, ->(k) { where(kind: k) }
      scope :recent, ->(n) { order(id: :desc).limit(n) }
    end
    model :Message, table: :messages do
      belongs_to :room, model: :Room
    end
    model :Tag, table: :tags do
    end
  RB

  ROOMS_COLS = "id, name, kind, archived, creator_id, created_at, updated_at"

  def read(src)
    Dir.mktmpdir("inline_rel") do |dir|
      file = File.join(dir, "inline.axum.rb")
      File.write(file, src)
      ir = AxumDsl.read(file)
      yield ir, file
    end
  end

  def refused(src, text)
    Dir.mktmpdir("inline_rel_ref") do |dir|
      file = File.join(dir, "inline.axum.rb")
      File.write(file, src)
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }
      assert_includes err.message, text
    end
  end

  def test_zero_step_read_terminals
    src = HEAD + <<~RB
      get "/all" do
        json(Room.all)
      end
      get "/count" do
        text(Room.count.to_s)
      end
      get "/first" do
        json(Room.first)
      end
      get "/first_bang" do
        json(Room.first!)
      end
      get "/last" do
        json(Room.last)
      end
      get "/exists" do
        text(Room.exists? ? "yes" : "no")
      end
      get "/exists_col" do
        text(Room.exists?(kind: "open") ? "yes" : "no")
      end
      get "/pick" do
        text(Room.pick(:kind) || "none")
      end
    RB
    read(src) do |ir, file|
      sqls = ir["queries"].map { |q| q["sql"] }
      assert_includes sqls, "SELECT #{ROOMS_COLS} FROM rooms"
      assert_includes sqls, "SELECT COUNT(*) FROM rooms"
      assert_includes sqls, "SELECT #{ROOMS_COLS} FROM rooms LIMIT 1"
      assert_includes sqls, "SELECT #{ROOMS_COLS} FROM rooms ORDER BY id DESC LIMIT 1"
      assert_includes sqls, "SELECT EXISTS(SELECT 1 FROM rooms)"
      assert_includes sqls, "SELECT EXISTS(SELECT 1 FROM rooms WHERE kind = 'open')"
      assert_includes sqls, "SELECT kind FROM rooms LIMIT 1"
      # Room.first and Room.first! share one prepared statement.
      assert_equal 1, ir["queries"].count { |q| q["sql"] == "SELECT #{ROOMS_COLS} FROM rooms LIMIT 1" }
      main = AxumDsl::Emit.files(ir, file)["src/main.rs"]
      assert_includes main, "RecordNotFound"
    end
  end

  def test_chained_reads_where_not_or_order_limit_offset_and_last
    src = HEAD + <<~'RB'
      params :Page do
        field :kind, :string
        field :lim, :i64
        field :off, :i64
      end
      get "/list", params: :Page do
        rows = Room.where(archived: false).where.not(kind: params[:kind]).order(id: :desc).limit(params[:lim]).offset(params[:off])
        json(rows)
      end
      get "/or" do
        rows = Room.where(kind: "open").or(Room.where(kind: "direct")).all
        json(rows)
      end
      get "/ordered_last" do
        json(Room.order(:name).last)
      end
      get "/post_query" do
        n = Room.where(archived: false).length
        names = Room.where(archived: false).map { |r| r.kind }
        first_kind = Room.where(archived: false).first&.kind || ""
        bang_kind = Room.where(archived: false).first!.kind
        cnt_plus = Room.where(archived: false).count + 1
        text("#{n}:#{names.length}:#{first_kind}:#{bang_kind}:#{cnt_plus}")
      end
    RB
    read(src) do |ir, _file|
      q_list = ir["queries"].find { |q| q["sql"].include?("OFFSET :p2") }
      assert q_list, "expected limit/offset query"
      assert_equal "SELECT #{ROOMS_COLS} FROM rooms WHERE archived = 0 AND kind <> :p0 ORDER BY id DESC LIMIT :p1 OFFSET :p2", q_list["sql"]
      assert_equal [["p0", "string"], ["p1", "i64"], ["p2", "i64"]], q_list["args"]
      assert_equal "list", q_list["shape"]

      q_or = ir["queries"].find { |q| q["sql"].include?("OR") }
      assert_equal "SELECT #{ROOMS_COLS} FROM rooms WHERE (kind = 'open') OR (kind = 'direct')", q_or["sql"]

      q_last = ir["queries"].find { |q| q["sql"].include?("ORDER BY name DESC LIMIT 1") }
      assert q_last, "expected reversed order for .order(:name).last"
      assert_equal "one", q_last["shape"]
    end
  end

  def test_joins_select_derived_record_and_chained_find_by
    src = HEAD + <<~'RB'
      params :Lookup do
        field :author, :string
        field :kind, :string
      end
      get "/joined", params: :Lookup do
        rows = Room.joins(:creator).where(creator: { name: params[:author] }).select(:id, :kind, author_name: col(:creator, :name))
        json(rows)
      end
      get "/shared_select" do
        rows = if true
          Room.where(archived: false).select(:id, :kind)
        else
          Room.where(archived: true).select(:id, :kind)
        end
        json(rows)
      end
      get "/fb", params: :Lookup do
        a = Room.where(archived: false).find_by(kind: params[:kind])
        b = Room.where(archived: false).find_by!(kind: params[:kind])
        text("#{a&.kind || ''}/#{b.kind}")
      end
    RB
    read(src) do |ir, _file|
      q_join = ir["queries"].find { |q| q["sql"].include?("JOIN users") }
      assert q_join
      assert_includes q_join["sql"], "SELECT rooms.id AS id, rooms.kind AS kind, users.name AS author_name FROM rooms JOIN users ON users.id = rooms.creator_id WHERE users.name = :p0"
      assert_equal [["p0", "string"]], q_join["args"]
      refute_equal "Room", q_join["record"], "select(...) must derive its own selection record"
      sel_rec = ir["records"].find { |r| r["name"] == q_join["record"] }
      assert_equal %w[id kind author_name], sel_rec["fields"].map { |f| f["name"] }

      # Chained find_by and find_by! share one prepared statement.
      fbs = ir["queries"].select { |q| q["sql"].include?("WHERE archived = 0 AND kind = :p0 LIMIT 1") }
      assert_equal 1, fbs.size
    end
  end

  def test_model_scopes_with_and_without_params_and_enums
    src = HEAD + <<~RB
      params :Filter do
        field :kind, :string
        field :n, :i64
      end
      get "/scoped", params: :Filter do
        json(Room.open_rooms.by_kind(params[:kind]).recent(params[:n]))
      end
      get "/admins" do
        json(User.where(role: :admin).all)
      end
    RB
    read(src) do |ir, _file|
      q = ir["queries"].find { |x| x["sql"].include?("ORDER BY id DESC LIMIT :p1") }
      assert q
      assert_equal "SELECT #{ROOMS_COLS} FROM rooms WHERE archived = 0 AND kind = :p0 ORDER BY id DESC LIMIT :p1", q["sql"]
      assert_equal [["p0", "string"], ["p1", "i64"]], q["args"]
      q_adm = ir["queries"].find { |x| x["sql"].include?("FROM users WHERE role = 1") }
      assert q_adm
    end
  end

  def test_writes_create_update_all_delete_all_destroy_bare_later_and_transaction
    src = HEAD + <<~RB
      params :NewRoom do
        field :name, :string
        field :creator_id, :i64
        field :id, :i64
      end
      post "/rooms", params: :NewRoom do
        id = Room.create!(name: params[:name], kind: "open", archived: false, creator_id: params[:creator_id])
        Tag.create!(room_id: id, label: "fresh")
        Room.where(id: id).update_all(archived: true)
        later do
          Message.where(room_id: id).delete_all
        end
        json(id)
      end
      delete "/rooms", params: :NewRoom do
        deleted = transaction do
          Room.where(id: params[:id]).destroy
        end
        text(deleted.to_s)
      end
    RB
    read(src) do |ir, _file|
      q_create = ir["queries"].find { |q| q["sql"].start_with?("INSERT INTO rooms") }
      assert q_create
      assert_equal "query", q_create["kind"]
      assert_equal "i64", q_create["rtype"]
      assert_includes q_create["sql"], "RETURNING id"
      assert_equal [["p0", "string"], ["p1", "i64"]], q_create["args"]

      # Table without id column compiles create! as execute without RETURNING.
      q_tag = ir["queries"].find { |q| q["sql"].start_with?("INSERT INTO tags") }
      assert q_tag
      assert_equal "execute", q_tag["kind"]
      refute_includes q_tag["sql"], "RETURNING"

      q_upd = ir["queries"].find { |q| q["sql"].start_with?("UPDATE rooms SET archived = 1 WHERE id = :p0") }
      assert q_upd
      assert_equal "execute", q_upd["kind"]

      q_del = ir["queries"].find { |q| q["sql"] == "DELETE FROM messages WHERE room_id = :p0" }
      assert q_del

      q_des = ir["queries"].find { |q| q["sqls"] }
      assert q_des
      assert_equal ["DELETE FROM messages WHERE room_id = :p0", "DELETE FROM rooms WHERE id = :p0"], q_des["sqls"]
    end
  end

  def test_create_with_current_default_and_has_secure_password
    src = <<~RB
      server "inline_defaults", version: "0.1.0"
      set :port, 8080
      database :sqlite, path: "x.db"
      table :users do
        field :id, :i64
        field :name, :string
        field :password_digest, :string
      end
      table :notes do
        field :id, :i64
        field :creator_id, :i64
        field :body, :string
      end
      model :User, table: :users do
        has_secure_password
      end
      model :Note, table: :notes do
        belongs_to :creator, model: :User, default: -> { current(:user) }
      end
      current :user, returns: :User?, required: :require_user do
        User.first
      end
      before_action :require_user do
        return render(plain: "nope", status: :unauthorized) if current(:user).nil?
        "continue"
      end
      params :Signup do
        field :name, :string
        field :password, :string
      end
      params :NewNote do
        field :body, :string
      end
      post "/signup", params: :Signup, skip: [:require_user] do
        id = User.create!(name: params[:name], password: params[:password])
        json(id)
      end
      post "/notes", params: :NewNote do
        id = Note.create!(body: params[:body])
        json(id)
      end
    RB
    read(src) do |ir, _file|
      q_user = ir["queries"].find { |q| q["sql"].start_with?("INSERT INTO users") }
      assert q_user
      assert_includes q_user["sql"], "password_digest"
      assert_equal ["p1"], q_user["hashed_args"]
      assert_equal "password", q_user["validate_password"]

      q_note = ir["queries"].find { |q| q["sql"].start_with?("INSERT INTO notes") }
      assert q_note
      assert_equal({ "creator_id" => "user" }, q_note["current_defaults"])
    end
  end

  def test_deduplication_and_dead_code_pruning
    src = HEAD + <<~RB
      params :A do
        field :n, :i64
        field :o, :i64
      end
      params :B do
        field :limit, :i64
        field :offset, :i64
      end
      get "/a", params: :A do
        json(Room.order(id: :desc).limit(params[:n]).offset(params[:o]))
      end
      get "/b", params: :B do
        json(Room.order(id: :desc).limit(params[:limit]).offset(params[:offset]))
      end
      controller "Unused" do
        def dead_helper
          Room.where(archived: true).count
        end
        get "/c" do
          text(Room.count.to_s)
        end
      end
    RB
    read(src) do |ir, _file|
      # /a and /b share ONE prepared statement; dead_helper's count is pruned.
      paged = ir["queries"].select { |q| q["sql"].include?("ORDER BY id DESC LIMIT :p0 OFFSET :p1") }
      assert_equal 1, paged.size
      refute ir["queries"].any? { |q| q["sql"].include?("archived = 1") }, "unused inline query must be pruned"
      assert_equal 2, ir["queries"].size
    end
  end

  def test_mysql_dialect_inline_relations
    src = HEAD.sub('database :sqlite, path: "x.db"', 'database :mysql, env: "DATABASE_URL"') + <<~'RB'
      params :Input do
        field :name, :string
        field :id, :i64
      end
      post "/rooms", params: :Input do
        id = Room.create!(name: params[:name], kind: "open", archived: false, creator_id: 1)
        Room.where(id: id).update_all(archived: true)
        json(id)
      end
      get "/rooms", params: :Input do
        rows = Room.where(archived: false).order(name: :nocase).limit(10).offset(0)
        json(rows)
      end
    RB
    read(src) do |ir, file|
      q_ins = ir["queries"].find { |q| q["sql"].start_with?("INSERT INTO rooms") }
      assert q_ins
      assert_equal true, q_ins["mysql_last_insert_id"]
      refute_includes q_ins["sql"], "RETURNING"
      assert_includes q_ins["sql"], "UTC_TIMESTAMP(6)"

      q_sel = ir["queries"].find { |q| q["sql"].include?("COLLATE utf8mb4_unicode_ci") }
      assert q_sel

      files = AxumDsl::Emit.files(ir, file)
      assert_includes files["src/main.rs"], "last_insert_id()"
    end
  end

  def test_refusals
    # Unknown column
    refused(HEAD + "get \"/x\" do\n  json(Room.where(nope: 1))\nend\n", "table `rooms` has no column `nope`")
    # Unknown step
    refused(HEAD + "get \"/x\" do\n  json(Room.where(archived: false).bogus(1))\nend\n", "`bogus` is not a relation operation here")
    # Non-table model
    no_table = HEAD + "model :Ghost do\nend\nget \"/x\" do\n  json(Ghost.all)\nend\n"
    refused(no_table, 'model "Ghost" names no table')
    # Bad limit / offset literal and dynamic types
    refused(HEAD + "get \"/x\" do\n  json(Room.limit(0))\nend\n", "`limit` takes a positive integer")
    refused(HEAD + "get \"/x\" do\n  n = \"ten\"\n  json(Room.limit(n))\nend\n", "i64")
    refused(HEAD + "get \"/x\" do\n  o = \"two\"\n  json(Room.limit(5).offset(o))\nend\n", "i64")
    # first! inside transaction
    refused(HEAD + "get \"/x\" do\n  r = transaction do\n    Room.where(archived: false).first!\n  end\n  json(r)\nend\n", "`first!` cannot run inside a `transaction`")
    # destroy with dependents outside transaction
    refused(HEAD + "delete \"/x\" do\n  Room.where(id: 1).destroy\n  head(:no_content)\nend\n", "inside a transaction")
    # create! chained after where
    refused(HEAD + "post \"/x\" do\n  json(Room.where(id: 1).create!(kind: \"open\", archived: false, creator_id: 1))\nend\n", "`create!` is called on the model directly")
    # Inline relation inside a pure record method
    rec_src = HEAD + "record :Room do\n  field :id, :i64\n  field :name, :string, optional: true\n  field :kind, :string\n  field :archived, :bool\n  field :creator_id, :i64\n  field :created_at, :time\n  field :updated_at, :time\n  def bad_m\n    Room.count\n  end\nend\nget \"/x\" do\n  json(Room.all)\nend\n"
    refused(rec_src, "record method `bad_m` of Room cannot use")
  end

  def test_subrelation_in_ids_and_before_action_inline_relations
    src = HEAD + <<~'RB'
      params :Ids do
        field :ids, :string
        field :body, :string
      end
      before_action :ensure_any_room do
        return render(plain: "empty", status: :service_unavailable) unless Room.exists?
        "continue"
      end
      get "/matching", params: :Ids do
        a = Room.where(id: in_ids(params[:ids])).all
        b = Room.where(id: Message.where(body: params[:body]).select(:room_id)).all
        text("#{a.length}:#{b.length}")
      end
    RB
    read(src) do |ir, _file|
      assert ir["queries"].any? { |q| q["sql"].include?("json_each") }, "expected in_ids query"
      assert ir["queries"].any? { |q| q["sql"].include?("WHERE id IN (SELECT room_id FROM messages WHERE body = :p0)") }, "expected SQL subrelation query"
      assert ir["queries"].any? { |q| q["sql"] == "SELECT EXISTS(SELECT 1 FROM rooms)" }
    end
  end

  def test_before_create_and_inline_update_and_emit_rust
    src = <<~'RB'
      server "inline_bc", version: "0.1.0"
      set :port, 8080
      database :sqlite, path: "x.db"
      table :items do
        field :id, :i64
        field :title, :string
        field :token, :string
        field :created_at, :time
        field :updated_at, :time
      end
      model :Item, table: :items do
        before_create { self.token ||= Random.uuid }
      end
      params :Edit do
        field :id, :i64
        field :title, :string
      end
      post "/items", params: :Edit do
        id = Item.create!(title: params[:title])
        Item.where(id: id).update(title: params[:title])
        json(id)
      end
    RB
    read(src) do |ir, file|
      q_ins = ir["queries"].find { |q| q["sql"].start_with?("INSERT INTO items") }
      assert q_ins
      assert_includes q_ins["sql"], "token"
      assert_includes q_ins["sql"], "randomblob"
      q_upd = ir["queries"].find { |q| q["sql"].start_with?("UPDATE items SET title = :p1, updated_at = CASE") }
      assert q_upd
      main = AxumDsl::Emit.files(ir, file)["src/main.rs"]
      assert_includes main, "query_item_inline_create("
      assert_includes main, "query_item_inline_update("
    end
  end

  if ENV["AXUM_CARGO"] == "1"
    def test_cargo_compiles_inline_relations_under_deny_warnings
      src = HEAD + <<~'RB'
        params :Page do
          field :kind, :string
          field :lim, :i64
          field :off, :i64
        end
        params :CreateRoom do
          field :name, :string
          field :creator_id, :i64
        end
        params :ById do
          field :id, :i64
        end
        get "/rooms", params: :Page do
          rows = Room.open_rooms.by_kind(params[:kind]).order(id: :desc).limit(params[:lim]).offset(params[:off])
          json(rows)
        end
        get "/rooms/summary" do
          rows = Room.joins(:creator).select(:id, :kind, author_name: col(:creator, :name)).limit(5)
          json(rows)
        end
        get "/rooms/stats" do
          c = Room.count
          e = Room.exists?(archived: false)
          p = Room.pick(:kind) || ""
          last_room = Room.last
          text("#{c}:#{e}:#{p}:#{last_room&.kind || ''}")
        end
        get "/rooms/:id", params: :ById do
          room = Room.where(archived: false).find_by!(id: params[:id])
          json(room)
        end
        post "/rooms", params: :CreateRoom do
          id = Room.create!(name: params[:name], kind: "open", archived: false, creator_id: params[:creator_id])
          Room.where(id: id).update_all(archived: false)
          json(id)
        end
        delete "/rooms/:id", params: :ById do
          n = transaction do
            Room.where(id: params[:id]).destroy
          end
          text(n.to_s)
        end
      RB
      Dir.mktmpdir("inline_rel_cargo") do |dir|
        app = File.join(dir, "app.axum.rb")
        out = File.join(dir, "out")
        File.write(app, src)
        _o, err, st = Open3.capture3(RbConfig.ruby, EXE, "build", app, "-o", out, "--emit-only")
        assert st.success?, "emit failed:\n#{err}"
        _co, cerr, cst = Open3.capture3({ "RUSTFLAGS" => "-Dwarnings" }, "cargo", "check", "--locked", chdir: out)
        assert cst.success?, "cargo check failed:\n#{cerr}"
      end
    end
  end
end
