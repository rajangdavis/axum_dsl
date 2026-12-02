ActiveRecord::Schema[8.2].define(version: 2025_01_01_000000) do
  create_table "rooms", force: :cascade do |t|
    t.string "name", null: false
  end
end
