# Vet-only fixture (bin/vet_lock): never built or run. Exercises database :mysql (sqlx 0.8 + rustls)
# so lib/axum_dsl/vetted/Cargo.lock covers the MySQL adapter.
server "vet_mysql", version: "0.1.0"
set :port, 8080

database :mysql, url: "mysql://root@127.0.0.1:3306/vet_mysql", env: "DATABASE_URL", pool: 16

record :Item do
  field :id, :i64
  field :name, :string
end

query :list_items, args: {}, returns: list(:Item), sql: "SELECT id, name FROM items ORDER BY id DESC"
execute :add_item, args: { name: :string }, sql: "INSERT INTO items (name) VALUES (:name)"

get "/items" do
  json(list_items())
end

post "/items" do
  n = transaction do
    add_item(name: "hello")
  end
  text("#{n}")
end
