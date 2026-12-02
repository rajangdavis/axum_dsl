# expect: `path:` is for `:sqlite`, not `:mysql`
server "refuse", version: "0.1.0"
set :port, 8080

database :mysql, path: "x.db", env: "DATABASE_URL"

get "/x" do
  text("ok")
end
