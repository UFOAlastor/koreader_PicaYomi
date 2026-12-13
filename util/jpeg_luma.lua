-- Project an 8-bit progressive YCbCr (4:4:4 / 4:2:2 / 4:4:0 / 4:2:0) image
-- onto its first (luminance) component.
-- Single-component AC scans are already in raster order and copied verbatim.
-- Interleaved DC scans have their Huffman symbols separated (and for subsampled
-- formats, reordered from MCU order to raster order using only 1 int16 per 8x8
-- block, ~200 KiB for a 2124x3000 page). Everything else (IDCT, crop, scale
-- and progressive reconstruction) stays with TurboJPEG.
local ffi = require("ffi")
local bit = require("bit")
local floor = math.floor
local ceil = math.ceil
local M = {}
local scratch = 256 * 1024

-- Standard Annex K luminance DC Huffman table (covers all categories 0..11).
local STD_DC_COUNTS = { 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 }
local STD_DC_ENC = {}
do
    local code, sym = 0, 0
    for len = 1, 16 do
        for _ = 1, STD_DC_COUNTS[len] do
            STD_DC_ENC[sym] = { code, len }
            code = code + 1
            sym = sym + 1
        end
        code = code * 2
    end
end

local function u16(data, pos)
    local a, b = data:byte(pos, pos + 1)
    return a * 256 + b
end

local function read_tables(data, pos, stop, tables, enc_tables)
    while pos < stop do
        local selector = data:byte(pos)
        assert(selector <= 3 or selector >= 16 and selector <= 19)
        local counts = pos + 1
        pos = pos + 17
        local lut = {}
        local enc = {}
        local code = 0
        for length = 1, 16 do
            local count = data:byte(counts + length - 1)
            assert(pos + count <= stop and code + count < 2 ^ length)
            if selector < 4 then
                for i = 0, count - 1 do
                    local category = data:byte(pos + i)
                    assert(category <= 11)
                    lut[2 ^ length + code + i] = category
                    enc[category] = { code + i, length }
                end
            end
            pos = pos + count
            code = (code + count) * 2
        end
        if selector < 4 then
            tables[selector] = lut
            enc_tables[selector] = enc
        end
    end
    assert(pos == stop)
end

local function dc_category(v)
    if v == 0 then return 0 end
    if v < 0 then v = -v end
    local c = 0
    while v > 0 do
        v = bit.rshift(v, 1)
        c = c + 1
    end
    return c
end

local function project(data, width, height, output, capacity, avail_extra)
    local blocks_x = ceil(width / 8)
    local blocks_y = ceil(height / 8)
    local blocks = blocks_x * blocks_y
    assert(blocks <= 512 * 1024 and data:sub(1, 2) == "\255\216")
    local source = ffi.cast("const uint8_t *", data)
    local used = 0
    local function copy(start, size)
        assert(used + size <= capacity)
        ffi.copy(output + used, source + start - 1, size)
        used = used + size
    end
    local function write(byte)
        assert(used < capacity)
        output[used] = byte
        used = used + 1
    end
    local src_interval, out_interval = 0, 0
    local function emit_dri(val)
        if out_interval == val then return end
        write(255); write(221); write(0); write(4)
        write(floor(val / 256)); write(val % 256)
        out_interval = val
    end
    local function emit_std_dc_dht(td)
        write(255); write(196); write(0); write(31); write(td)
        for i = 1, 16 do write(STD_DC_COUNTS[i]) end
        for i = 0, 11 do write(i) end
    end
    local tables, enc_tables = {}, {}
    local function make_reader(first, stop)
        local pos, remaining, value = first, 0, 0
        local function read_bit()
            if remaining == 0 then
                assert(pos < stop)
                value = source[pos - 1]
                pos = pos + 1
                if value == 255 then
                    assert(pos < stop and source[pos - 1] == 0)
                    pos = pos + 1
                end
                remaining = 8
            end
            remaining = remaining - 1
            return bit.band(bit.rshift(value, remaining), 1)
        end
        local function read_symbol(lut)
            local code, length = 1, 0
            repeat
                code = 2 * code + read_bit()
                length = length + 1
            until lut[code] or length == 16
            local category = assert(lut[code])
            local amplitude = 0
            for _ = 1, category do amplitude = 2 * amplitude + read_bit() end
            return code, length, category, amplitude
        end
        local function finish()
            assert(pos == stop)
        end
        return read_bit, read_symbol, finish
    end
    local function make_writer()
        local buffer, count = 0, 0
        local function put(bits, length)
            buffer = buffer * 2 ^ length + bits
            count = count + length
            while count >= 8 do
                count = count - 8
                local byte = floor(buffer / 2 ^ count)
                write(byte)
                if byte == 255 then write(0) end
                buffer = buffer % 2 ^ count
            end
        end
        local function flush()
            if count > 0 then put(2 ^ (8 - count) - 1, 8 - count) end
        end
        return put, flush
    end
    local function write_dc_444(first, stop, selectors, refinement, block_count)
        local read_bit, read_symbol, finish = make_reader(first, stop)
        local put, flush = make_writer()
        for _ = 1, block_count do
            for component = 1, 3 do
                if refinement then
                    local b = read_bit()
                    if component == 1 then put(b, 1) end
                else
                    local code, length, category, amplitude = read_symbol(selectors[component])
                    if component == 1 then
                        put(code - 2 ^ length, length)
                        put(amplitude, category)
                    end
                end
            end
        end
        finish()
        flush()
    end

    local hs, vs, mcu_x, mcu_y, mcu_total = 1, 1, blocks_x, blocks_y, blocks

    -- Scan entropy segment, skipping restart markers for `unit_count` MCUs/blocks.
    local function scan_end(first, unit_count, on_segment, copy_rst)
        local remaining, restart = unit_count, 0
        while true do
            local last = assert(data:find("\255[^%z]", first))
            local count = src_interval > 0 and math.min(src_interval, remaining) or remaining
            if on_segment then on_segment(first, last, count) end
            remaining = remaining - count
            local marker = data:byte(last + 1)
            if remaining == 0 then
                assert(marker < 208 or marker > 215)
                return last
            end
            assert(marker == 208 + restart)
            if copy_rst then copy(last, 2) end
            first, restart = last + 2, (restart + 1) % 8
        end
    end

    copy(1, 2)
    local pos, frame, scans, dc_seen = 3, false, 0, false
    local interleaved_passes = 0
    for _ = 1, 256 do
        assert(data:byte(pos) == 255)
        local marker = data:byte(pos + 1)
        if marker == 217 then
            assert(frame and dc_seen)
            copy(pos, 2)
            return ffi.string(output, used)
        end
        local length = u16(data, pos + 2)
        local first, stop = pos + 4, pos + 2 + length
        assert(length >= 2 and stop <= #data + 1)
        if marker == 194 then
            assert(not frame and length == 17 and data:byte(first) == 8)
            assert(u16(data, first+1) == height and u16(data, first+3) == width and data:byte(first+5) == 3)
            local id1, s1 = data:byte(first + 6, first + 7)
            local id2, s2 = data:byte(first + 9, first + 10)
            local id3, s3 = data:byte(first + 12, first + 13)
            assert(id1 == 1 and id2 == 2 and id3 == 3 and s2 == 17 and s3 == 17)
            assert(s1 == 17 or s1 == 34 or s1 == 33 or s1 == 18)
            hs, vs = floor(s1 / 16), s1 % 16
            mcu_x, mcu_y = ceil(width / (8 * hs)), ceil(height / (8 * vs))
            mcu_total = mcu_x * mcu_y
            copy(pos, 2); write(0); write(11)
            copy(first, 5); write(1)
            write(1); write(17); write(data:byte(first + 8))
            frame = true
        elseif marker == 196 or marker == 219 then
            if marker == 196 then read_tables(data, first, stop, tables, enc_tables) end
            copy(pos, stop-pos)
        elseif marker == 221 then
            assert(length == 4)
            src_interval = u16(data, first)
        elseif marker == 218 then
            scans = scans + 1
            assert(frame and scans <= 32)
            local components = data:byte(first)
            assert((components == 1 or components == 3) and length == 6 + 2*components)
            local last
            if components == 1 then
                local id = data:byte(first+1)
                assert(id >= 1 and id <= 3)
                local unit_count = id == 1 and blocks or mcu_total
                last = scan_end(stop, unit_count)
                if id == 1 then
                    emit_dri(src_interval)
                    copy(pos, last-pos)
                    if data:byte(stop-3) == 0 then dc_seen = true end
                end
            else
                assert(data:byte(stop-3) == 0 and data:byte(stop-2) == 0)
                interleaved_passes = interleaved_passes + 1
                assert(interleaved_passes <= 4)
                local refine = data:byte(stop-1) >= 16
                local selectors = {}
                local y_td = floor(data:byte(first + 2) / 16)
                for c = 1, 3 do
                    local id, selector = data:byte(first+2*c-1, first+2*c)
                    assert(id == c)
                    if not refine then selectors[c] = assert(tables[floor(selector/16)]) end
                end
                if hs == 1 and vs == 1 then
                    emit_dri(src_interval)
                    copy(pos, 2); write(0); write(8); write(1)
                    copy(first+1, 2); copy(stop-3, 3)
                    last = scan_end(stop, blocks, function(sfirst, slast, count)
                        write_dc_444(sfirst, slast, selectors, refine, count)
                    end, true)
                else
                    local grid_bytes = refine and blocks or (blocks * 2)
                    assert(grid_bytes <= avail_extra)
                    local raw_grid = ffi.C.malloc(grid_bytes)
                    assert(raw_grid ~= nil)
                    local ok_grid, err_grid = pcall(function()
                        local grid = ffi.cast(refine and "uint8_t *" or "int16_t *", raw_grid)
                        local mcu_idx = 0
                        last = scan_end(stop, mcu_total, function(sfirst, slast, count)
                            local read_bit, read_symbol, finish = make_reader(sfirst, slast)
                            local pred_y = 0
                            for _ = 1, count do
                                local mx = mcu_idx % mcu_x
                                local my = floor(mcu_idx / mcu_x)
                                mcu_idx = mcu_idx + 1
                                for dy = 0, vs - 1 do
                                    local by = my * vs + dy
                                    local row_off = by * blocks_x
                                    for dx = 0, hs - 1 do
                                        local bx = mx * hs + dx
                                        if refine then
                                            local b = read_bit()
                                            if bx < blocks_x and by < blocks_y then
                                                grid[row_off + bx] = b
                                            end
                                        else
                                            local _, _, cat, amp = read_symbol(selectors[1])
                                            local diff = 0
                                            if cat > 0 then
                                                local half = 2 ^ (cat - 1)
                                                diff = amp >= half and amp or (amp - (2 * half - 1))
                                            end
                                            pred_y = pred_y + diff
                                            if bx < blocks_x and by < blocks_y then
                                                grid[row_off + bx] = pred_y
                                            end
                                        end
                                    end
                                end
                                if refine then
                                    read_bit(); read_bit()
                                else
                                    read_symbol(selectors[2])
                                    read_symbol(selectors[3])
                                end
                            end
                            finish()
                        end, false)
                        emit_dri(0)
                        local enc
                        if not refine then
                            enc = enc_tables[y_td]
                            local complete = enc ~= nil
                            if complete then
                                local prev_chk = 0
                                for i = 0, blocks - 1 do
                                    local val = grid[i]
                                    if not enc[dc_category(val - prev_chk)] then
                                        complete = false
                                        break
                                    end
                                    prev_chk = val
                                end
                            end
                            if not complete then
                                emit_std_dc_dht(y_td)
                                enc = STD_DC_ENC
                            end
                        end
                        copy(pos, 2); write(0); write(8); write(1)
                        copy(first+1, 2); copy(stop-3, 3)
                        local put, flush = make_writer()
                        if refine then
                            for i = 0, blocks - 1 do put(grid[i], 1) end
                        else
                            local prev = 0
                            for i = 0, blocks - 1 do
                                local val = grid[i]
                                local diff = val - prev
                                prev = val
                                local cat = dc_category(diff)
                                local e = assert(enc[cat])
                                put(e[1], e[2])
                                if cat > 0 then
                                    local amp = diff >= 0 and diff or (diff + 2 ^ cat - 1)
                                    put(amp, cat)
                                end
                            end
                        end
                        flush()
                    end)
                    ffi.C.free(raw_grid)
                    if not ok_grid then error(err_grid, 0) end
                end
                dc_seen = true
            end
            stop = last
        elseif marker ~= 254 and (marker < 224 or marker > 239) then
            return nil
        end
        pos = stop
    end
end

-- Caller verifies TurboJPEG's input colorspace and charges the retained buffer
-- across every subsequent native allocation. No file or global cache is used.
function M.prepare(data, width, height, available)
    local blocks = ceil(width / 8) * ceil(height / 8)
    local extra = math.min(blocks * 2, 1024 * 1024)
    -- At the handoff both the temporary output and its exact-sized Lua
    -- string can be live. The temporary allocation is released on every exit.
    local capacity = math.min(#data + ceil(blocks / 4) + 256, math.floor((available - scratch - extra) / 2))
    if capacity < 128 then return nil end
    local buf = ffi.C.malloc(capacity)
    if buf == nil then return nil end
    local ok, result = pcall(project, data, width, height, ffi.cast("uint8_t *", buf), capacity, extra)
    ffi.C.free(buf)
    if ok then return result end
end

return M
