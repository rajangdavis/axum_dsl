# expect: duplicate `schema`
server "refuse", version: "0.1.0"
set :port, 8080

database :sqlite, path: "x.db"
schema "bad_schema/rooms.rb"
schema "bad_schema/rooms.rb"

query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"

get "/x" do
  text(count_rooms.to_s)
end
