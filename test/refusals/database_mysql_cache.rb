# expect: currently SQLite-only
server "refuse", version: "0.1.0"
set :port, 8080

database :mysql, env: "DATABASE_URL"
query :one, args: {}, returns: :i64, sql: "SELECT 1"

get "/x", cache: :private do
  text("#{one()}")
end
