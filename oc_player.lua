--[[
oc_player.lua - OCV video player for OpenComputers
=====================================================================
Plays .ocv video files on OC screens. Requires a GPU and screen.

Usage:
  oc_player <path/to/video.ocv>

Controls (keyboard required):
  Space   - Pause / Resume
  Esc     - Stop
  R       - Restart

File format (.ocv):
  [0..3]   Magic: "OCV1"
  [4..5]   Width (uint16 LE)
  [6..7]   Height (uint16 LE)
  [8..11]  Frame count (uint32 LE)
  [12..13] FPS (uint16 LE)
  [14..]   Raw RGB24 pixel data, width*height*3 bytes per frame
--]]

local component = require("component")
local event = require("event")
local computer = require("computer")
local io = require("io")

-- Argument parsing
local args = {...}
if #args < 1 then
    io.write("Usage: oc_player <path/to/video.ocv>\n")
    return
end

local filePath = args[1]

-- Component check
local gpu = component.gpu
if not gpu then
    io.write("Error: No GPU component found.\n")
    return
end

-- Read file
local file, err = io.open(filePath, "rb")
if not file then
    io.write("Error: Cannot open file: " .. tostring(err) .. "\n")
    return
end

-- Read header only (14 bytes); frame data will be read on-demand during playback
local data = file:read(14)

if not data or #data < 14 then
    io.write("Error: File too small or invalid.\n")
    return
end

-- Parse header
local magic = data:sub(1, 4)
if magic ~= "OCV1" then
    io.write("Error: Invalid format (expected OCV1, got " .. magic .. ")\n")
    return
end

local function readU16(str, offset)
    return string.byte(str, offset) | (string.byte(str, offset + 1) << 8)
end

local function readU32(str, offset)
    return string.byte(str, offset)
         | (string.byte(str, offset + 1) << 8)
         | (string.byte(str, offset + 2) << 16)
         | (string.byte(str, offset + 3) << 24)
end

local width      = readU16(data, 5)
local height     = readU16(data, 7)
local frameCount = readU32(data, 9)
local fps        = readU16(data, 13)

io.write(string.format("Resolution: %dx%d\n", width, height))
io.write(string.format("Frames:     %d\n", frameCount))
io.write(string.format("FPS:        %d\n", fps))
io.write(string.format("Data:       %d bytes\n", #data))

-- Screen setup
local maxW, maxH = gpu.maxResolution()
if width > maxW or height > maxH then
    io.write(string.format(
        "Warning: Video %dx%d exceeds screen max %dx%d, will be clipped.\n",
        width, height, maxW, maxH
    ))
end

gpu.setResolution(width, height)
gpu.setForeground(0xFFFFFF)
gpu.setBackground(0x000000)
gpu.fill(1, 1, width, height, " ")

-- Ring buffer: cache multiple frames to absorb disk I/O latency
local frameBytes = width * height * 3
local function readFrameData(frameIndex)
    file:seek("set", 14 + frameIndex * frameBytes)
    return file:read(frameBytes)
end

-- Target ~40KB for frame cache, at least 4 frames, at most 60
local RING_SIZE = math.max(4, math.min(60, math.floor(40960 / frameBytes)))
RING_SIZE = math.min(RING_SIZE, frameCount)

-- Parallel tables: ringData[slot] = raw bytes, ringIdx[slot] = frameIndex (or nil)
local ringData = {}
local ringIdx = {}
local ringReadEnd = 0  -- frames 0..ringReadEnd-1 have been read into the ring

-- Initial fill: cache as many frames as the ring can hold
local initialFill = math.min(RING_SIZE, frameCount)
for i = 0, initialFill - 1 do
    local slot = i % RING_SIZE + 1
    ringData[slot] = readFrameData(i)
    ringIdx[slot] = i
end
ringReadEnd = initialFill

-- Helpers
local YIELD_INTERVAL = 5    -- yield every N rows to avoid OC watchdog

local function renderFrame(frameIndex)
    local slot = frameIndex % RING_SIZE + 1
    local frameData
    if ringIdx[slot] == frameIndex then
        -- Cache hit
        frameData = ringData[slot]
        ringData[slot] = nil
        ringIdx[slot] = nil  -- free this slot for future refill
    else
        -- Buffer underrun: read directly from disk
        frameData = readFrameData(frameIndex)
        -- Opportunistic refill: cache the next frame if its slot is free
        if ringReadEnd < frameCount then
            local refillSlot = ringReadEnd % RING_SIZE + 1
            if ringIdx[refillSlot] == nil then
                ringData[refillSlot] = readFrameData(ringReadEnd)
                ringIdx[refillSlot] = ringReadEnd
                ringReadEnd = ringReadEnd + 1
            end
        end
        if not frameData then return end
    end
    local pos = 1

    for y = 0, height - 1 do
        -- Yield periodically to avoid OC watchdog
        if (y + 1) % YIELD_INTERVAL == 0 then
            event.pull(0)
        end

        local x = 0
        while x < width do
            local r, g, b = string.byte(frameData, pos, pos + 2)
            local color = (r << 16) | (g << 8) | b
            pos = pos + 3
            x = x + 1
            local startX = x

            -- Extend run of identical pixels
            while x < width do
                local nr, ng, nb = string.byte(frameData, pos, pos + 2)
                if nr ~= r or ng ~= g or nb ~= b then break end
                pos = pos + 3
                x = x + 1
            end

            local run = x - startX + 1
            gpu.setBackground(color)
            gpu.fill(startX, y + 1, run, 1, " ")
        end
    end
end

-- Main playback loop
local running = true
local frame   = 0
local startTime = computer.uptime()
local interval  = 1.0 / fps

io.write("\nPlaying...  [Space] pause  [Esc] stop  [R] restart\n")

while running and frame < frameCount do
    -- Render this frame
    renderFrame(frame)
    frame = frame + 1

    -- If all frames played, exit cleanly
    if frame >= frameCount then break end

    -- Wait until it's time for the next frame, accepting events
    local expectedTime = frame * interval
    local sleepTime = (startTime + expectedTime) - computer.uptime()

    if sleepTime > 0 then
        -- Use wait time to refill the ring buffer
        local deadline = computer.uptime() + sleepTime
        while ringReadEnd < frameCount and computer.uptime() < deadline do
            local refillSlot = ringReadEnd % RING_SIZE + 1
            if ringIdx[refillSlot] == nil then
                ringData[refillSlot] = readFrameData(ringReadEnd)
                ringIdx[refillSlot] = ringReadEnd
                ringReadEnd = ringReadEnd + 1
            else
                break  -- slot still occupied, wait for consumer
            end
        end
        local remaining = deadline - computer.uptime()
        local evt = nil
        if remaining > 0 then
            evt = {event.pull(remaining)}
        end
        -- Handle key events from event.pull or from leftover sleepTime
        -- (reconstruct the event handling for the shorter sleep)
        if evt then
        if evt[1] == "key_down" then
            local code = evt[3]
            if code == 1 then          -- Esc -> stop
                running = false
            elseif code == 57 then     -- Space -> pause
                io.write("Paused\n")

                -- Blocking wait inside pause
                while running do
                    local evt2 = {event.pull()}
                    if evt2[1] == "key_down" then
                        local c2 = evt2[3]
                        if c2 == 57 then     -- Space -> resume
                            startTime = computer.uptime() - frame * interval
                            io.write("Resumed\n")
                            break
                        elseif c2 == 1 then  -- Esc -> stop
                            running = false
                            break
                        elseif c2 == 21 then -- R -> restart
                            frame = 0
                            startTime = computer.uptime()
                            gpu.setBackground(0x000000)
                            gpu.fill(1, 1, width, height, " ")
                            io.write("Restarting\n")
                            break
                        end
                    end
                end
            elseif code == 21 then     -- R -> restart
                frame = 0
                startTime = computer.uptime()
                gpu.setBackground(0x000000)
                gpu.fill(1, 1, width, height, " ")
                io.write("Restarting\n")
            end
        end
        end
    else
        -- Behind schedule: check for events briefly, then continue
        local evt = {event.pull(0)}
        if evt[1] == "key_down" then
            local code = evt[3]
            if code == 1 then
                running = false
            elseif code == 57 then
                io.write("Paused\n")
                while running do
                    local evt2 = {event.pull()}
                    if evt2[1] == "key_down" then
                        local c2 = evt2[3]
                        if c2 == 57 then
                            startTime = computer.uptime() - frame * interval
                            io.write("Resumed\n")
                            break
                        elseif c2 == 1 then
                            running = false
                            break
                        elseif c2 == 21 then
                            frame = 0
                            startTime = computer.uptime()
                            gpu.setBackground(0x000000)
                            gpu.fill(1, 1, width, height, " ")
                            io.write("Restarting\n")
                            break
                        end
                    end
                end
            elseif code == 21 then
                frame = 0
                startTime = computer.uptime()
                gpu.setBackground(0x000000)
                gpu.fill(1, 1, width, height, " ")
                io.write("Restarting\n")
            end
        end
    end
end

-- Cleanup
file:close()
gpu.setBackground(0x000000)
gpu.fill(1, 1, width, height, " ")
io.write(string.format("Done. Played %d/%d frames.\n", frame, frameCount))
