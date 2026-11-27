# expect: `layout: nil` is `layout: false` here, as in Rails
server "refuse", version: "0.1.0"
set :port, 8080

get "/x" do
  render :page, layout: nil
end
