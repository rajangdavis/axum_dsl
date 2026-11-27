# expect: already answered this request at line
server "refuse", version: "0.1.0"
set :port, 8080

get "/" do
  redirect_to "/x"
  text("never runs")
end
