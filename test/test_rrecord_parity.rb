# frozen_string_literal: true

# Wave 6 RRecord parity tests (RR2): aggregates (sum/average/minimum/maximum), pluck/ids/none,
# atomic mutators (increment!/decrement!/touch), find_or_create_by, dependent: (:nullify /
# :restrict_with_error / :restrict_with_exception), counter_cache SQL helpers, and includes(:assoc)
# eager-loading plans across both SQLite and MySQL dialects.
#
#   ruby -Ilib -Itest test/test_rrecord_parity.rb
require "minitest/autorun"
require "tmpdir"
require "axum_dsl"

class TestRrecordParity < Minitest::Test
  R = AxumDsl::Db::Rel
  NOW_SQLITE = "strftime('%Y-%m-%d %H:%M:%f', 'now')"
  NOW_MYSQL  = "LEFT(DATE_FORMAT(UTC_TIMESTAMP(6), '%Y-%m-%d %H:%i:%s.%f'), 23)"

  def self.c(name, type, optional = false) = { name: name, type: type, optional: optional }

  SCHEMA = {
    "users" => [c("id", :i64), c("name", :string), c("articles_count", :i64)],
    "articles" => [
      c("id", :i64), c("author_id", :i64, true), c("title", :string), c("subtitle", :string, true),
      c("views", :i64), c("price", :f64), c("published", :bool), c("comments_count", :i64),
      c("published_at", :time, true), c("created_at", :time), c("updated_at", :time)
    ],
    "comments" => [
      c("id", :i64), c("article_id", :i64, true), c("body", :string),
      c("created_at", :time), c("updated_at", :time)
    ],
    "notes" => [
      c("id", :i64), c("noteable_type", :string, true), c("noteable_id", :i64, true), c("body", :string)
    ],
    "events" => [c("id", :i64), c("last_seen_at", :time, true)],
    "tags" => [c("article_id", :i64), c("label", :string)]
  }.freeze

  def rel(table) = R.from(table)
  def col(name, table = nil) = R::Col.new(table, name)
  def arg(name) = R::Arg.new(name)
  def lit(val) = R::Lit.new(val)
  def eq(name, val, table = nil) = R::Eq.new(col(name, table), val)

  def dsl_head(adapter: :sqlite)
    db = adapter == :mysql ? 'database :mysql, env: "DATABASE_URL"' : 'database :sqlite, path: "x.db"'
    <<~RB
      server "rrecord_parity", version: "0.1.0"
      set :port, 8080
      #{db}
      table :users do
        field :id, :i64
        field :name, :string
        field :articles_count, :i64
      end
      table :articles do
        field :id, :i64
        field :author_id, :i64
        field :title, :string
        field :subtitle, :string, optional: true
        field :views, :i64
        field :price, :f64
        field :published, :bool
        field :comments_count, :i64
        field :token, :string, optional: true
        field :published_at, :time, optional: true
        field :created_at, :time
        field :updated_at, :time
      end
      table :comments do
        field :id, :i64
        field :article_id, :i64
        field :body, :string
        field :created_at, :time
        field :updated_at, :time
      end
      table :notes do
        field :id, :i64
        field :noteable_type, :string
        field :noteable_id, :i64
        field :body, :string
      end
      table :events do
        field :id, :i64
        field :last_seen_at, :time, optional: true
      end
      table :tags do
        field :article_id, :i64
        field :label, :string
      end
      model :User, table: :users do
        has_many :articles, foreign_key: :author_id
        has_many :comments, through: :articles
      end
      model :Article, table: :articles do
        belongs_to :author, model: :User, foreign_key: :author_id
        has_many :comments, model: :Comment
        has_many :notes, model: :Note, as: :noteable
        scope :published_only, -> { where(published: true) }
        before_create { self.token ||= Random.uuid }
      end
      model :Comment, table: :comments do
        belongs_to :article, model: :Article
      end
      model :Note, table: :notes do
      end
      model :Event, table: :events do
      end
      model :Tag, table: :tags do
      end
    RB
  end

  def read(src)
    Dir.mktmpdir("rrecord_parity") do |dir|
      file = File.join(dir, "app.rbst")
      File.write(file, src)
      ir = AxumDsl.read(file)
      yield ir, file
    end
  end

  def refused(src, expected)
    Dir.mktmpdir("rrecord_parity_ref") do |dir|
      file = File.join(dir, "app.rbst")
      File.write(file, src)
      err = assert_raises(AxumDsl::CompileError) { AxumDsl.read(file) }
      assert_includes err.message, expected
    end
  end

  # --- 1. Db::Rel aggregates, pluck, ids, none (SQLite & MySQL) -------------------------------------------------

  def test_rel_aggregates_sqlite_and_mysql
    %i[sqlite mysql].each do |dialect|
      base = rel("articles").where(eq("published", lit(true)))

      s_i64 = R.sum(base, col("views"), SCHEMA, dialect: dialect)
      assert_equal "SELECT COALESCE(SUM(views), 0) FROM articles WHERE published = 1", s_i64[:sql]
      assert_equal({ shape: :scalar, type: :i64, optional: false }, s_i64[:returns])

      s_f64 = R.sum(base, col("price"), SCHEMA, dialect: dialect)
      assert_equal "SELECT COALESCE(SUM(price), 0) FROM articles WHERE published = 1", s_f64[:sql]
      assert_equal({ shape: :scalar, type: :f64, optional: false }, s_f64[:returns])

      avg = R.average(base, col("views"), SCHEMA, dialect: dialect)
      assert_equal "SELECT AVG(views) FROM articles WHERE published = 1", avg[:sql]
      assert_equal({ shape: :scalar, type: :f64, optional: true }, avg[:returns])

      min_i = R.minimum(base, col("views"), SCHEMA, dialect: dialect)
      assert_equal "SELECT MIN(views) FROM articles WHERE published = 1", min_i[:sql]
      assert_equal({ shape: :scalar, type: :i64, optional: true }, min_i[:returns])

      max_f = R.maximum(base, col("price"), SCHEMA, dialect: dialect)
      assert_equal "SELECT MAX(price) FROM articles WHERE published = 1", max_f[:sql]
      assert_equal({ shape: :scalar, type: :f64, optional: true }, max_f[:returns])

      min_s = R.minimum(base, col("title"), SCHEMA, dialect: dialect)
      assert_equal({ shape: :scalar, type: :string, optional: true }, min_s[:returns])

      max_t = R.maximum(base, col("created_at"), SCHEMA, dialect: dialect)
      assert_equal "SELECT MAX(created_at) FROM articles WHERE published = 1", max_t[:sql]
      assert_equal({ shape: :scalar, type: :time, optional: true }, max_t[:returns])
    end
  end

  def test_rel_aggregates_refusals
    err = assert_raises(AxumDsl::CompileError) { R.sum(rel("articles"), col("title"), SCHEMA) }
    assert_includes err.message, "sum takes a numeric column"

    err = assert_raises(AxumDsl::CompileError) { R.sum(rel("articles"), col("published"), SCHEMA) }
    assert_includes err.message, "sum takes a numeric column"

    err = assert_raises(AxumDsl::CompileError) { R.average(rel("articles"), col("title"), SCHEMA) }
    assert_includes err.message, "average takes a numeric column"

    err = assert_raises(AxumDsl::CompileError) { R.minimum(rel("articles"), col("published"), SCHEMA) }
    assert_includes err.message, "minimum takes an orderable column"

    err = assert_raises(AxumDsl::CompileError) { R.maximum(rel("articles"), col("published"), SCHEMA) }
    assert_includes err.message, "maximum takes an orderable column"

    ordered = rel("articles").order_by(R::Order.new(col("id"), false, false))
    err = assert_raises(AxumDsl::CompileError) { R.sum(ordered, col("views"), SCHEMA) }
    assert_includes err.message, "sum takes a relation without order"
  end

  def test_rel_pluck_ids_and_none_sqlite_and_mysql
    %i[sqlite mysql].each do |dialect|
      r = rel("articles").where(eq("published", lit(true))).order_by(R::Order.new(col("id"), true, false)).limited(10)
      p_title = R.pluck(r, col("title"), SCHEMA, dialect: dialect)
      assert_equal "SELECT title FROM articles WHERE published = 1 ORDER BY id DESC LIMIT 10", p_title[:sql]
      assert_equal({ shape: :scalar_list, type: :string, optional: false }, p_title[:returns])

      p_sub = R.pluck(rel("articles"), col("subtitle"), SCHEMA, dialect: dialect)
      assert_equal({ shape: :scalar_list, type: :string, optional: true }, p_sub[:returns])

      ids_res = R.ids(r, SCHEMA, dialect: dialect)
      assert_equal "SELECT id FROM articles WHERE published = 1 ORDER BY id DESC LIMIT 10", ids_res[:sql]
      assert_equal({ shape: :scalar_list, type: :i64, optional: false }, ids_res[:returns])

      none_res = R.all(rel("articles").none, SCHEMA, dialect: dialect)
      assert_includes none_res[:sql], "FROM articles WHERE 1 = 0"
    end
  end

  # --- 2. Db::Rel atomic mutators & find_or_create_by (SQLite & MySQL) ------------------------------------------

  def test_rel_increment_decrement_and_touch_sqlite_and_mysql
    { sqlite: NOW_SQLITE, mysql: NOW_MYSQL }.each do |dialect, now_sql|
      r = rel("articles").where(eq("id", arg("id")))

      inc1 = R.increment(r, :views, 1, SCHEMA, dialect: dialect)
      assert_equal "UPDATE articles SET views = views + 1 WHERE id = :id", inc1[:sql]
      assert_equal({ shape: :execute }, inc1[:returns])

      inc_arg = R.increment(r, :views, arg("by"), SCHEMA, dialect: dialect)
      assert_equal "UPDATE articles SET views = views + :by WHERE id = :id", inc_arg[:sql]

      dec_f = R.decrement(r, :price, 2.5, SCHEMA, dialect: dialect)
      assert_equal "UPDATE articles SET price = price - 2.5 WHERE id = :id", dec_f[:sql]

      t_default = R.touch(r, SCHEMA, dialect: dialect)
      assert_equal "UPDATE articles SET updated_at = #{now_sql} WHERE id = :id", t_default[:sql]

      t_col = R.touch(r, SCHEMA, column: :published_at, dialect: dialect)
      assert_equal "UPDATE articles SET published_at = #{now_sql}, updated_at = #{now_sql} WHERE id = :id", t_col[:sql]

      t_only = R.touch(rel("events").where(eq("id", arg("id"))), SCHEMA, column: :last_seen_at, dialect: dialect)
      assert_equal "UPDATE events SET last_seen_at = #{now_sql} WHERE id = :id", t_only[:sql]
    end

    err = assert_raises(AxumDsl::CompileError) { R.increment(rel("articles"), :title, 1, SCHEMA) }
    assert_includes err.message, "increment! takes a numeric column"

    err = assert_raises(AxumDsl::CompileError) { R.decrement(rel("articles"), :published, 1, SCHEMA) }
    assert_includes err.message, "decrement! takes a numeric column"

    err = assert_raises(AxumDsl::CompileError) { R.touch(rel("articles"), SCHEMA, column: :views) }
    assert_includes err.message, "expected :time or :string"
  end

  def test_rel_find_or_create_by_sqlite_and_mysql
    { sqlite: ["INSERT OR IGNORE INTO", NOW_SQLITE], mysql: ["INSERT IGNORE INTO", NOW_MYSQL] }.each do |dialect, (ins_kw, now_sql)|
      r = rel("articles").where(eq("published", lit(true)))
      out = R.find_or_create_by(r, { "title" => arg("title"), "author_id" => lit(7) }, SCHEMA, dialect: dialect)
      assert_includes out[:find_sql], "FROM articles WHERE published = 1 AND title = :title AND author_id = 7 LIMIT 1"
      assert_equal "#{ins_kw} articles (published, title, author_id, created_at, updated_at) VALUES (1, :title, 7, #{now_sql}, #{now_sql})",
                   out[:insert_sql]
      assert_equal out[:find_sql], out[:sql]
      assert_equal out[:find_sql], out[:find_or_create]["find_sql"]
      assert_equal out[:insert_sql], out[:find_or_create]["insert_sql"]
      assert_equal %w[published title author_id], out[:find_or_create]["columns"]
    end
  end

  # --- 3. dependent: :nullify / :restrict_with_error / :restrict_with_exception & counter_cache -----------------

  def test_rel_destroy_dependent_nullify_and_polymorphic_sqlite_and_mysql
    %i[sqlite mysql].each do |dialect|
      plan = [
        { table: "articles", fk: "author_id", discriminator: nil, mode: :nullify, dependents: [] },
        { table: "notes", fk: "noteable_id", discriminator: { "noteable_type" => "User" }, mode: :nullify, dependents: [] }
      ]
      out = R.destroy(rel("users").where(eq("id", arg("id"))), plan, SCHEMA, dialect: dialect)
      assert_equal [
        "UPDATE articles SET author_id = NULL WHERE author_id = :id",
        "UPDATE notes SET noteable_id = NULL, noteable_type = NULL WHERE noteable_type = 'User' AND noteable_id = :id",
        "DELETE FROM users WHERE id = :id"
      ], out.map { |s| s[:sql] }

      # Non-PK parent predicate uses subquery IN (...)
      sub_out = R.destroy(rel("users").where(eq("name", arg("name"))), [plan[0]], SCHEMA, dialect: dialect)
      assert_equal [
        "UPDATE articles SET author_id = NULL WHERE author_id IN (SELECT id FROM users WHERE name = :name)",
        "DELETE FROM users WHERE name = :name"
      ], sub_out.map { |s| s[:sql] }
    end
  end

  def test_rel_destroy_dependent_restrict_checks_sqlite_and_mysql
    %i[sqlite mysql].each do |dialect|
      plan = [
        { table: "articles", fk: "author_id", discriminator: nil, mode: :restrict_with_error, dependents: [] },
        { table: "notes", fk: "noteable_id", discriminator: { "noteable_type" => "User" }, mode: :restrict_with_exception, dependents: [] }
      ]
      res = R.destroy_plan_sql(rel("users").where(eq("id", arg("id"))), plan, SCHEMA, dialect: dialect)
      assert_equal 2, res[:checks].size
      assert_equal :restrict_with_error, res[:checks][0][:mode]
      assert_equal "SELECT EXISTS(SELECT 1 FROM articles WHERE author_id = :id)", res[:checks][0][:sql]
      assert_equal({ shape: :scalar, type: :bool, optional: false }, res[:checks][0][:returns])
      assert_includes res[:checks][0][:error_message], "articles"

      assert_equal :restrict_with_exception, res[:checks][1][:mode]
      assert_equal "SELECT EXISTS(SELECT 1 FROM notes WHERE noteable_type = 'User' AND noteable_id = :id)", res[:checks][1][:sql]
      assert_equal ["DELETE FROM users WHERE id = :id"], res[:statements].map { |s| s[:sql] }

      checks_only = R.destroy_restrict_checks(rel("users").where(eq("id", arg("id"))), plan, SCHEMA, dialect: dialect)
      assert_equal res[:checks], checks_only

      # Rel.destroy prefixes check entries (tagged with restrict:) before statements
      flat = R.destroy(rel("users").where(eq("id", arg("id"))), plan, SCHEMA, dialect: dialect)
      assert_equal :restrict_with_error, flat[0][:restrict]
      assert_equal :restrict_with_exception, flat[1][:restrict]
      assert_equal "DELETE FROM users WHERE id = :id", flat[2][:sql]
    end

    bad_plan = [{ table: "articles", fk: "author_id", discriminator: nil, mode: :nullify,
                  dependents: [{ table: "comments", fk: "article_id", discriminator: nil, mode: :delete_all, dependents: [] }] }]
    err = assert_raises(AxumDsl::CompileError) { R.destroy(rel("users").where(eq("id", lit(1))), bad_plan, SCHEMA) }
    assert_includes err.message, "is :nullify, so it can not have dependents"
  end

  def test_rel_counter_cache_helpers_sqlite_and_mysql
    assert_equal "comments_count", R.counter_cache_column("comments", true)
    assert_equal "total_comments", R.counter_cache_column("comments", :total_comments)

    %i[sqlite mysql].each do |dialect|
      assert_equal "UPDATE articles SET comments_count = comments_count + 1 WHERE id = :parent_id",
                   R.counter_cache_inc_sql("articles", "comments_count", schema: SCHEMA, dialect: dialect)
      assert_equal "UPDATE articles SET comments_count = comments_count - 1 WHERE id = :parent_id",
                   R.counter_cache_dec_sql("articles", "comments_count", schema: SCHEMA, dialect: dialect)
      assert_equal "UPDATE users SET articles_count = articles_count + 3 WHERE id = :author_id",
                   R.counter_cache_inc_sql("users", :articles_count, schema: SCHEMA, id_arg: :author_id, step: 3, dialect: dialect)
      inc_stmt = R.counter_cache_inc("articles", "comments_count", schema: SCHEMA, dialect: dialect)
      assert_equal({ sql: "UPDATE articles SET comments_count = comments_count + 1 WHERE id = :parent_id", returns: { shape: :execute } }, inc_stmt)
      dec_stmt = R.counter_cache_dec("articles", "comments_count", schema: SCHEMA, dialect: dialect)
      assert_equal({ sql: "UPDATE articles SET comments_count = comments_count - 1 WHERE id = :parent_id", returns: { shape: :execute } }, dec_stmt)
    end

    err = assert_raises(AxumDsl::CompileError) { R.counter_cache_inc_sql("articles", "title", schema: SCHEMA) }
    assert_includes err.message, "must be numeric"

    err = assert_raises(AxumDsl::CompileError) { R.counter_cache_inc_sql("articles", "comments_count", step: 0) }
    assert_includes err.message, "positive integer"
  end

  # --- 4. Db::Rel preload_query for includes(:assoc) (SQLite & MySQL) -------------------------------------------

  def test_rel_preload_query_sqlite_and_mysql
    has_many = { name: "comments", kind: :has_many, target_model: "Comment", target_table: "comments",
                 foreign_key: "article_id", owner_key: "id", discriminator: nil, conditions: nil, through: nil }
    belongs_to = { name: "author", kind: :belongs_to, target_model: "User", target_table: "users",
                   foreign_key: "author_id", owner_key: "author_id", discriminator: nil, conditions: nil, through: nil }
    poly = { name: "notes", kind: :has_many, target_model: "Note", target_table: "notes",
             foreign_key: "noteable_id", owner_key: "id", discriminator: { "noteable_type" => "Article" }, conditions: nil, through: nil }

    hm_sq = R.preload_query(has_many, SCHEMA, dialect: :sqlite)
    assert_equal "SELECT id, article_id, body, created_at, updated_at FROM comments WHERE article_id IN (SELECT value FROM json_each('[' || :ids || ']'))", hm_sq["sql"]
    assert_equal "id", hm_sq["parent_key"]
    assert_equal "article_id", hm_sq["child_key"]

    hm_my = R.preload_query(has_many, SCHEMA, dialect: :mysql)
    assert_equal "SELECT id, article_id, body, created_at, updated_at FROM comments WHERE article_id IN (SELECT value FROM JSON_TABLE(CONCAT('[', :ids, ']'), '$[*]' COLUMNS(value BIGINT PATH '$')) AS _ids)", hm_my["sql"]

    bt_sq = R.preload_query(belongs_to, SCHEMA, dialect: :sqlite)
    assert_equal "SELECT id, name, articles_count FROM users WHERE id IN (SELECT value FROM json_each('[' || :ids || ']'))", bt_sq["sql"]
    assert_equal "author_id", bt_sq["parent_key"]
    assert_equal "id", bt_sq["child_key"]

    poly_my = R.preload_query(poly, SCHEMA, dialect: :mysql)
    assert_includes poly_my["sql"], "WHERE noteable_type = 'Article' AND noteable_id IN (SELECT value FROM JSON_TABLE("
  end

  # --- 5. Full DSL end-to-end: aggregates, none, pluck, ids, mutators, find_or_create_by, includes --------------

  def test_inline_aggregates_and_none_end_to_end_sqlite_and_mysql
    %i[sqlite mysql].each do |adapter|
      src = dsl_head(adapter: adapter) + <<~'RB'
        get "/stats" do
          total_views = Article.where(published: true).sum(:views)
          total_price = Article.sum(:price)
          avg_views = Article.where(published: true).average(:views)
          min_views = Article.minimum(:views)
          max_price = Article.maximum(:price)
          first_title = Article.minimum(:title)
          latest_ts = Article.maximum(:created_at)
          empty_cnt = Article.none.count
          ts_str = latest_ts.nil? ? "" : latest_ts.iso8601
          text("#{total_views}:#{total_price}:#{avg_views || 0.0}:#{min_views || 0}:#{max_price || 0.0}:#{first_title || ''}:#{ts_str}:#{empty_cnt}")
        end
        get "/none_rows" do
          json(Article.none)
        end
        get "/or_none" do
          json(Article.where(published: true).or(Article.none).all)
        end
      RB
      read(src) do |ir, file|
        sqls = ir["queries"].map { |q| q["sql"] }
        assert_includes sqls, "SELECT COALESCE(SUM(views), 0) FROM articles WHERE published = 1"
        assert_includes sqls, "SELECT COALESCE(SUM(price), 0) FROM articles"
        assert_includes sqls, "SELECT AVG(views) FROM articles WHERE published = 1"
        assert_includes sqls, "SELECT MIN(views) FROM articles"
        assert_includes sqls, "SELECT MAX(price) FROM articles"
        assert_includes sqls, "SELECT MIN(title) FROM articles"
        assert_includes sqls, "SELECT MAX(created_at) FROM articles"
        assert_includes sqls, "SELECT COUNT(*) FROM articles WHERE 1 = 0"
        assert(sqls.any? { |s| s.include?("FROM articles WHERE 1 = 0") && !s.include?("COUNT") })
        assert(sqls.any? { |s| s.include?("WHERE (published = 1) OR (1 = 0)") })

        q_sum_i = ir["queries"].find { |q| q["sql"] == "SELECT COALESCE(SUM(views), 0) FROM articles WHERE published = 1" }
        assert_equal "i64", q_sum_i["type"]
        assert_equal false, q_sum_i["nilable"]

        q_sum_f = ir["queries"].find { |q| q["sql"] == "SELECT COALESCE(SUM(price), 0) FROM articles" }
        assert_equal "f64", q_sum_f["type"]
        assert_equal false, q_sum_f["nilable"]

        q_avg = ir["queries"].find { |q| q["sql"] == "SELECT AVG(views) FROM articles WHERE published = 1" }
        assert_equal "f64", q_avg["type"]
        assert_equal true, q_avg["nilable"]

        q_ts = ir["queries"].find { |q| q["sql"] == "SELECT MAX(created_at) FROM articles" }
        assert_equal "time", q_ts["type"]
        assert_equal true, q_ts["nilable"]

        files = AxumDsl::Emit.files(ir, file)
        assert files["src/main.rs"], "expected emitted Rust for #{adapter}"
      end
    end
  end

  def test_inline_pluck_and_ids_sql_generation_sqlite_and_mysql
    %i[sqlite mysql].each do |adapter|
      src = dsl_head(adapter: adapter) + <<~RB
        get "/titles" do
          xs = Article.where(published: true).order(id: :desc).limit(5).pluck(:title)
          json(xs)
        end
        get "/ids" do
          xs = Article.where(published: true).ids
          json(xs)
        end
      RB
      read(src) do |ir, _file|
        q_pluck = ir["queries"].find { |q| q["sql"] == "SELECT title FROM articles WHERE published = 1 ORDER BY id DESC LIMIT 5" }
        assert q_pluck, "expected pluck query on #{adapter}"
        assert_equal true, q_pluck["scalar_list"]
        assert_equal "string", q_pluck["type"]

        q_ids = ir["queries"].find { |q| q["sql"] == "SELECT id FROM articles WHERE published = 1" }
        assert q_ids, "expected ids query on #{adapter}"
        assert_equal true, q_ids["scalar_list"]
        assert_equal "i64", q_ids["type"]
      end
    end
  end

  def test_inline_mutators_and_find_or_create_by_sqlite_and_mysql
    { sqlite: [NOW_SQLITE, "INSERT OR IGNORE INTO", "randomblob"],
      mysql:  [NOW_MYSQL,  "INSERT IGNORE INTO",    "LOWER(UUID())"] }.each do |adapter, (now_sql, ins_kw, uuid_frag)|
      src = dsl_head(adapter: adapter) + <<~RB
        params :Bump do
          field :id, :i64
          field :delta, :i64
          field :title, :string
        end
        post "/bump", params: :Bump do
          Article.where(id: params[:id]).increment!(:views)
          Article.where(id: params[:id]).increment!(:views, params[:delta])
          Article.where(id: params[:id]).decrement!(:price, 1.5)
          Article.where(id: params[:id]).touch
          Article.where(id: params[:id]).touch(:published_at)
          Event.where(id: params[:id]).touch(:last_seen_at)
          row = Article.where(published: true).find_or_create_by(title: params[:title], author_id: 1)
          json(row)
        end
      RB
      read(src) do |ir, file|
        sqls = ir["queries"].map { |q| q["sql"] }
        assert_includes sqls, "UPDATE articles SET views = views + 1 WHERE id = :p0"
        assert_includes sqls, "UPDATE articles SET views = views + :p1 WHERE id = :p0"
        assert_includes sqls, "UPDATE articles SET price = price - 1.5 WHERE id = :p0"
        assert_includes sqls, "UPDATE articles SET updated_at = #{now_sql} WHERE id = :p0"
        assert_includes sqls, "UPDATE articles SET published_at = #{now_sql}, updated_at = #{now_sql} WHERE id = :p0"
        assert_includes sqls, "UPDATE events SET last_seen_at = #{now_sql} WHERE id = :p0"

        foc = ir["queries"].find { |q| q["find_or_create"] }
        assert foc, "expected find_or_create metadata on #{adapter}"
        assert_includes foc["find_or_create"]["find_sql"], "WHERE published = 1 AND title = :p0 AND author_id = 1 LIMIT 1"
        assert_includes foc["find_or_create"]["insert_sql"], "#{ins_kw} articles ("
        assert_includes foc["find_or_create"]["insert_sql"], uuid_frag
        refute_includes foc["find_or_create"]["find_sql"], uuid_frag

        files = AxumDsl::Emit.files(ir, file)
        assert files["src/main.rs"], "expected emitted Rust for #{adapter}"
      end
    end
  end

  def test_inline_includes_preload_plan_sqlite_and_mysql
    { sqlite: "json_each('[' || :ids || ']')",
      mysql:  "JSON_TABLE(CONCAT('[', :ids, ']'), '$[*]' COLUMNS(value BIGINT PATH '$')) AS _ids" }.each do |adapter, in_sql|
      src = dsl_head(adapter: adapter) + <<~RB
        get "/feed" do
          rows = Article.where(published: true).includes(:author, :comments, :notes).all
          json(rows)
        end
        get "/one" do
          row = Article.includes(:comments).first
          json(row)
        end
      RB
      read(src) do |ir, file|
        feed = ir["queries"].find { |q| q["includes"]&.size == 3 }
        assert feed, "expected 3 preload plans on #{adapter}"
        assert_equal %w[author comments notes], feed["includes"].map { |p| p["association"] }

        author_p, comments_p, notes_p = feed["includes"]
        assert_equal "belongs_to", author_p["kind"]
        assert_equal "author_id", author_p["parent_key"]
        assert_equal "id", author_p["child_key"]
        assert_includes author_p["sql"], "FROM users WHERE id IN (SELECT value FROM #{in_sql})"

        assert_equal "has_many", comments_p["kind"]
        assert_equal "id", comments_p["parent_key"]
        assert_equal "article_id", comments_p["child_key"]
        assert_includes comments_p["sql"], "FROM comments WHERE article_id IN (SELECT value FROM #{in_sql})"

        assert_equal "has_many", notes_p["kind"]
        assert_includes notes_p["sql"], "WHERE noteable_type = 'Article' AND noteable_id IN (SELECT value FROM #{in_sql})"

        files = AxumDsl::Emit.files(ir, file)
        assert files["src/main.rs"], "expected emitted Rust for #{adapter}"
      end
    end
  end

  def test_declared_query_and_execute_relation_blocks
    clean = dsl_head(adapter: :sqlite).sub(
      "  before_create { self.token ||= Random.uuid }
end",
      <<~INNER
        before_create { self.token ||= Random.uuid }
        query :total_views, args: {}, returns: :i64 do
          where(published: true).sum(:views)
        end
        query :avg_price, args: {}, returns: :f64? do
          average(:price)
        end
        query :earliest_article, args: {}, returns: :string? do
          minimum(:created_at)
        end
        query :with_comments, args: {}, returns: list(:Article) do
          includes(:comments)
        end
        execute :bump_views, args: { id: :i64, by: :i64 } do
          where(id: arg(:id)).increment!(:views, arg(:by))
        end
        execute :touch_pub, args: { id: :i64 } do
          where(id: arg(:id)).touch_all(:published_at)
        end
      end
      INNER
    ) + <<~'RB'
      get "/q" do
        bump_views(id: 1, by: 2)
        touch_pub(id: 1)
        rows = with_comments()
        text("#{total_views()}:#{avg_price() || 0.0}:#{earliest_article() || ''}:#{rows.length}")
      end
    RB
    read(clean) do |ir, file|
      by_name = ir["queries"].to_h { |q| [q["name"], q] }
      assert_equal "SELECT COALESCE(SUM(views), 0) FROM articles WHERE published = 1", by_name["total_views"]["sql"]
      assert_equal "SELECT AVG(price) FROM articles", by_name["avg_price"]["sql"]
      assert_equal "SELECT MIN(created_at) FROM articles", by_name["earliest_article"]["sql"]
      assert_equal "UPDATE articles SET views = views + :by WHERE id = :id", by_name["bump_views"]["sql"]
      assert_equal "UPDATE articles SET published_at = #{NOW_SQLITE}, updated_at = #{NOW_SQLITE} WHERE id = :id", by_name["touch_pub"]["sql"]
      assert_equal ["comments"], by_name["with_comments"]["includes"].map { |p| p["association"] }
      assert AxumDsl::Emit.files(ir, file)["src/main.rs"]
    end
  end

  def test_compile_time_refusals
    # Non-numeric sum / average
    refused(dsl_head + %q(get "/x" do text(Article.sum(:title).to_s) end), "sum takes a numeric column")
    refused(dsl_head + %q(get "/x" do text((Article.average(:title) || 0.0).to_s) end), "average takes a numeric column")
    # Non-orderable minimum / maximum
    refused(dsl_head + %q(get "/x" do text((Article.minimum(:published) || false).to_s) end), "minimum takes an orderable column")
    # Non-numeric increment! / decrement!
    refused(dsl_head + %q(post "/x" do Article.where(id: 1).increment!(:title); head(:no_content) end), "increment! takes a numeric column")
    refused(dsl_head + %q(post "/x" do Article.where(id: 1).decrement!(:published); head(:no_content) end), "decrement! takes a numeric column")
    # Non-timestamp touch(:col)
    refused(dsl_head + %q(post "/x" do Article.where(id: 1).touch(:views); head(:no_content) end), "expected :time or :string")
    # ids on table without id column
    refused(dsl_head + %q(get "/x" do json(Tag.ids) end), "table `tags` has no column `id`")
    # Unknown association in includes
    refused(dsl_head + %q(get "/x" do json(Article.includes(:commentz).all) end), "has no association `:commentz`")
    # Duplicate association in includes
    refused(dsl_head + %q(get "/x" do json(Article.includes(:comments, :comments).all) end), "`:comments` is already in `includes`")
    # through: association in includes
    refused(dsl_head + %q(get "/x" do json(User.includes(:comments).all) end), "does not support the `through:` association")
    # includes combined with scalar/write terminal
    refused(dsl_head + %q(get "/x" do text(Article.includes(:comments).count.to_s) end), "`includes` preloads associations for row queries")
    refused(dsl_head + %q(post "/x" do Article.includes(:comments).delete_all; head(:no_content) end), "`includes` preloads associations for queries")
    # select missing parent_key required by includes
    refused(dsl_head + %q(get "/x" do json(Article.select(:title).includes(:comments).all) end), "needs `:id` in `select(...)`")
  end
end
