# expect: `database :mysql` requires `url:` or `env:`
server "refuse", version: "0.1.0"
set :port, 8080

database :mysql

get "/x" do
  text("ok")
end
