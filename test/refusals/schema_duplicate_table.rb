# expect: duplicate table `rooms`
server "refuse", version: "0.1.0"
set :port, 8080

database :sqlite, path: "x.db"
schema "bad_schema/rooms.rb"

table :rooms do
  field :id, :i64
  field :name, :string
end

query :count_rooms, args: {}, returns: :i64, sql: "SELECT COUNT(*) FROM rooms"

get "/x" do
  text(count_rooms.to_s)
end
