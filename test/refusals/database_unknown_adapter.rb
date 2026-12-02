# expect: `:postgres` is not an adapter yet; supported adapters: `:sqlite`, `:mysql`
server "refuse", version: "0.1.0"
set :port, 8080

database :postgres, path: "x.db"

get "/x" do
  text("ok")
end
