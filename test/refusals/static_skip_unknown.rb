# expect: static `/assets` skips `:nope`, but no `before :nope` filter is declared
server "refuse", version: "0.1.0"
set :port, 8080

before_action :authenticate do
  "continue"
end

static "/assets", dir: "public", skip: [:nope]

get "/" do
  text("ok")
end
