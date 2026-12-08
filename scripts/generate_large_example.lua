-- Generate a 50,000-row realistic financial transactions CSV in examples/transactions_50k.csv
-- Usage: nvim --headless -u NONE -c "lua dofile('scripts/generate_large_example.lua')" -c "qall!"

local out_path = "examples/transactions_50k.csv"
local num_rows = 50000

local merchants = {
  "CloudHost Inc",
  "Nordic Coffee Co",
  "Metro Transit",
  "Apex Hardware",
  "Studio Supply",
  "GreenLeaf Market",
  "Skyline Airlines",
  "BookVault Press",
  "Velocity Logistics",
  "Pulse Health Lab",
}
local categories = { "Infrastructure", "Travel", "Supplies", "Dining", "Software", "Logistics", "Payroll" }
local currencies = { "USD", "EUR", "GBP", "JPY", "BRL", "CAD" }
local statuses = { "settled", "settled", "settled", "pending", "flagged", "refunded" }

local f = assert(io.open(out_path, "wb"))
f:write("tx_id,account,merchant,category,amount,currency,status,settled,tx_date,memo\n")

local buf = {}
for i = 1, num_rows do
  local day = (i % 28) + 1
  local month = ((math.floor(i / 4000)) % 12) + 1
  local status = statuses[(i % #statuses) + 1]
  local raw_amount = ((i * 37) % 245000) / 100.0
  if status == "refunded" then
    raw_amount = -raw_amount
  elseif i % 250 == 0 then
    raw_amount = 0.0
  end
  local memo = ""
  if status == "flagged" then
    memo = "Manual compliance review required"
  elseif i % 7 == 0 then
    memo = "null"
  elseif i % 11 == 0 then
    memo = string.format("Invoice #%05d", i)
  end

  buf[#buf + 1] = string.format(
    "TX-%07d,%06d,%s,%s,%.2f,%s,%s,%s,2026-%02d-%02d,%s\n",
    i,
    1000 + (i % 500),
    merchants[(i % #merchants) + 1],
    categories[(i % #categories) + 1],
    raw_amount,
    currencies[(i % #currencies) + 1],
    status,
    (status == "settled") and "true" or "false",
    month,
    day,
    memo
  )

  if #buf >= 5000 then
    f:write(table.concat(buf))
    buf = {}
  end
end

if #buf > 0 then
  f:write(table.concat(buf))
end
f:close()
print("Generated " .. out_path .. " (" .. tostring(num_rows) .. " rows)")
