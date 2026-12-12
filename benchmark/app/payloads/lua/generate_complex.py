#!/usr/bin/env python3
"""Generate a fixed, checked 2000-line Lua parsing and execution workload."""

import argparse
from pathlib import Path


SOURCE_LINES = 2000
FUNCTION_COUNT = 40
RECORDS_PER_FUNCTION = 8
SEED_COUNT = 256


def reference_checksum(seeds):
    checksum = sum(seeds)
    for function_id in range(1, FUNCTION_COUNT + 1):
        seed = seeds[function_id - 1]
        records = []
        for record_index in range(1, RECORDS_PER_FUNCTION + 1):
            value = seed + function_id * 13 + record_index * 7
            label = f"node:{function_id}:{record_index}"
            records.append((value, label, (value + record_index) % 3))
        subtotal = 0
        buckets = [0, 0, 0]
        for record_index, (value, label, tag) in enumerate(records, 1):
            if tag == 0:
                adjusted = value * 2 + function_id
            elif tag == 1:
                adjusted = value + record_index * 11
            else:
                adjusted = value - record_index + function_id * 3
            decoded_function, decoded_record = map(int, label.split(":")[1:])
            text_score = len(label) + ord(label[0]) + decoded_function + decoded_record
            buckets[tag] += adjusted
            subtotal += adjusted + text_score
        checksum += subtotal + buckets[0] * 3 + buckets[1] * 5 + buckets[2] * 7
    return checksum


def function_source(function_id):
    return f"""local function task_{function_id:02d}(seed)
    local function_id = {function_id}
    local records = {{}}
    local buckets = {{0, 0, 0}}
    for record_index = 1, {RECORDS_PER_FUNCTION} do
        local value = seed + function_id * 13 + record_index * 7
        local label = string.format("node:%d:%d", function_id, record_index)
        records[record_index] = {{
            value = value,
            label = label,
            tag = (value + record_index) % 3,
        }}
    end
    local subtotal = 0
    for record_index, record in ipairs(records) do
        local adjusted
        if record.tag == 0 then
            adjusted = record.value * 2 + function_id
        elseif record.tag == 1 then
            adjusted = record.value + record_index * 11
        else
            adjusted = record.value - record_index + function_id * 3
        end
        local decoded_function, decoded_record = string.match(record.label, "^node:(%d+):(%d+)$")
        decoded_function = assert(tonumber(decoded_function))
        decoded_record = assert(tonumber(decoded_record))
        assert(decoded_function == function_id)
        assert(decoded_record == record_index)
        local text_score = #record.label + string.byte(record.label, 1)
        text_score = text_score + decoded_function + decoded_record
        local bucket_index = record.tag + 1
        buckets[bucket_index] = buckets[bucket_index] + adjusted
        subtotal = subtotal + adjusted + text_score
    end
    local weighted = buckets[1] * 3
    weighted = weighted + buckets[2] * 5
    weighted = weighted + buckets[3] * 7
    assert(#records == {RECORDS_PER_FUNCTION})
    local result = subtotal + weighted
    assert(result > 0)
    assert(result % 1 == 0)
    return result
end""".splitlines()


def generate_source():
    seeds = [((seed_index * 37) % 997) + 1 for seed_index in range(1, SEED_COUNT + 1)]
    expected = reference_checksum(seeds)
    functions = []
    for function_id in range(1, FUNCTION_COUNT + 1):
        functions.extend(function_source(function_id))
    footer = [
        "local checksum = 0",
        "for seed_index, seed in ipairs(seeds) do",
        "    checksum = checksum + seed",
        "end",
    ]
    footer.extend(
        f"checksum = checksum + task_{function_id:02d}(seeds[{function_id}])"
        for function_id in range(1, FUNCTION_COUNT + 1)
    )
    footer.extend([
        "local function normalize_log_batch(reps)",
        '    local line = "2026-12-12 INFO req_id=1048576 user=alice_01 path=/api/v2/items/42 status=200 latency=13ms\\n"',
        '    local doc = string.rep(line, 2048) .. "END_MARKER_OK"',
        "    local total = 0",
        "    for r = 1, reps do",
        "        local u = string.upper(doc)",
        "        local l = string.lower(u)",
        "        local rev = string.reverse(l)",
        '        local s = string.find(u, "END_MARKER_OK", 1, true)',
        "        total = total + #rev + (s or 0)",
        "    end",
        "    return total",
        "end",
        "local batch_total = normalize_log_batch(6)",
        "assert(batch_total > 0)",
        f'assert(checksum == {expected}, "complex workload checksum mismatch")',
        'print(string.format("APP_OK lua workload=complex lines=2000 functions=40 '
        'calls=40 records=320 seeds=256 checksum=%d", checksum))',
    ])
    fixed_lines = len(functions) + len(footer) + 2
    seed_lines = SOURCE_LINES - fixed_lines
    if not 1 <= seed_lines <= SEED_COUNT:
        raise ValueError("Source layout cannot represent the fixed input in 2000 lines")
    input_lines = []
    for line_index in range(seed_lines):
        start = line_index * SEED_COUNT // seed_lines
        stop = (line_index + 1) * SEED_COUNT // seed_lines
        input_lines.append("    " + ", ".join(str(value) for value in seeds[start:stop]) + ",")
    lines = ["local seeds = {", *input_lines, "}", *functions, *footer]
    if len(lines) != SOURCE_LINES:
        raise ValueError("Unexpected source line count")
    return "\n".join(lines) + "\n", expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path, help="Output Lua source path")
    args = parser.parse_args()
    source, checksum = generate_source()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(source, encoding="utf-8")
    print(f"Generated {args.output}: lines={SOURCE_LINES} functions={FUNCTION_COUNT} "
          f"records={FUNCTION_COUNT * RECORDS_PER_FUNCTION} checksum={checksum}")


if __name__ == "__main__":
    main()
