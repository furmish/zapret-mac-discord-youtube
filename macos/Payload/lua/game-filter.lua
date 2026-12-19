-- A known Discord or STUN flow is handled by the preceding voice profile.
-- After a service restart, encrypted RTP may arrive before discovery. Do not
-- inject datagrams into a plausible RTP/RTCP flow while it is still unknown.
local function media_packet(data)
    if #data < 12 then return false end
    local first, second = data:byte(1, 2)
    if first >> 6 ~= 2 then return false end
    if second >= 200 and second <= 204 then
        local hi, lo = data:byte(3, 4)
        return ((hi * 256 + lo) + 1) * 4 <= #data
    end
    local pt = second & 0x7f
    if pt < 96 or pt > 127 then return false end
    local header = 12 + (first & 0x0f) * 4
    if header + 1 > #data then return false end
    if first & 0x10 ~= 0 then
        if header + 4 > #data then return false end
        local hi, lo = data:byte(header + 3, header + 4)
        header = header + 4 + (hi * 256 + lo) * 4
    end
    return header < #data
end

function game_fake(ctx, desync)
    if desync.l7payload == "unknown" and media_packet(desync.dis.payload) then
        return
    end
    return fake(ctx, desync)
end
