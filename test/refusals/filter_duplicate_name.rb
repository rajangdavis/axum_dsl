# expect: duplicate `before_action :authenticate` filter
server "refuse", version: "0.1.0"
set :port, 8080

before_action :authenticate do
  "continue"
end

before_action :authenticate do
  "continue"
end

get "/" do
  text("ok")
end
