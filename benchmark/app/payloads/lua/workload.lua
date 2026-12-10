local rounds = tonumber(arg[1]) or 20
assert(rounds >= 1 and rounds <= 10000 and rounds % 1 == 0)
local checksum = 0
for round = 1, rounds do
    local records = {}
    for index = 1, 2000 do
        records[index] = {value = index + round, text = string.format("item:%d", index)}
    end
    for index = 1, 2000 do
        local decoded = tonumber(string.match(records[index].text, "item:(%d+)"))
        assert(decoded == index)
        checksum = checksum + records[index].value + decoded
    end
    records = nil
    collectgarbage("collect")
end
assert(checksum == 4002000 * rounds + 1000 * rounds * (rounds + 1))
print(string.format("APP_OK lua rounds=%d checksum=%d", rounds, checksum))
