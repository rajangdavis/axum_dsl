# expect: `where_not` is `where.not` here, as in Rails
server "refuse", version: "0.1.0"
set :port, 8080

database :sqlite, path: "x.db"

table :rooms do
  field :id, :i64
  field :kind, :string
end

record :RoomId do
  field :id, :i64
end

model :Room, table: :rooms do
  query :q, args: {}, returns: list(:RoomId) do where_not(kind: "direct").select(:id) end
end

get "/x" do
  text("x")
end
