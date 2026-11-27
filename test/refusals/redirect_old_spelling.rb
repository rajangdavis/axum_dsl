# expect: `redirect` is `redirect_to` here, as in Rails
server "refuse", version: "0.1.0"
set :port, 8080

get "/x" do
  redirect("/y")
end
