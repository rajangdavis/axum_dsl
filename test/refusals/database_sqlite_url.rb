# expect: `url:` is for `:mysql`, not `:sqlite`
server "refuse", version: "0.1.0"
set :port, 8080

database :sqlite, path: "x.db", url: "mysql://root@127.0.0.1/x"

get "/x" do
  text("ok")
end
