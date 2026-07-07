--[[
oc_player_thread.lua - OCV video player with OpenOS Thread API
=====================================================================
Plays .ocv video files on OC screens. Uses background threads for
keyboard input and frame prefetching, so the render loop stays clean.

Usage:
  oc_player_thread <path/to/video.ocv>

Controls (keyboard required):
  Space   - Pause / Resume
  Esc     - Stop
  R       - Restart

Architecture (3 threads):
  Input thread  (detached) — listens for key_down events, sets shared state
  Prefetch thread (detached) — fills ring buffer from disk in background
  Main thread   — pure render loop: read from ring → render → sleep

Differences from oc_player.lua:
  - Keyboard handling lives entirely in its own thread (no duplicated code)
  - Prefetching runs continuously in background (not only during sleep windows)
  - Pause no longer blocks the entire program (prefetcher keeps caching)
  - Main loop is ~60% shorter and only responsible for rendering
  - event.pull(0) inside renderFrame naturally yields to other threads
--]]

local component = require("component")
local event = require("event")
local computer = require("computer")
local io = require("io")
local thread = require("thread")

-- Argument parsing
local args = {...}
if #args < 1 then
    io.write("Usage: oc_player_thread <path/to/video.ocv>\n")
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

-- Read header only (14 bytes); frame data read on-demand by prefetcher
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
local dataBytes = 14 + frameCount * width * height * 3
io.write(string.format("Data:       %d bytes\n", dataBytes))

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

-- Helpers
local frameBytes = width * height * 3
local function readFrameData(frameIndex)
    file:seek("set", 14 + frameIndex * frameBytes)
    return file:read(frameBytes)
end

-- Target ~40KB for frame cache, at least 4 frames, at most 60
local RING_SIZE = math.max(4, math.min(60, math.floor(40960 / frameBytes)))
RING_SIZE = math.min(RING_SIZE, frameCount)

local YIELD_INTERVAL = 5    -- yield every N rows to avoid OC watchdog

local function renderFrame(frameData)
    local pos = 1
    for y = 0, height - 1 do
        -- Yield periodically to avoid OC watchdog and let other threads run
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

--===========================================================
-- Shared state (accessed from all threads)
-- Safe in OC: threads are cooperative — no preemptive switching
--===========================================================
local state = "playing"          -- "playing" | "paused" | "stopped"
local restartRequested = false

local ring = {}                  -- ring[slot] = raw bytes, or nil
local ringFrame = {}             -- ringFrame[slot] = frame index
local ringReadPtr = 0            -- next frame the renderer will consume
local ringWritePtr = 0           -- next frame the prefetcher will write

-- Timing
local currentFrame = 0
local startTime = computer.uptime()
local interval = 1.0 / fps
local pausedDuration = 0         -- accumulated pause time for timing correction

--===========================================================
-- Background Thread: Input Handler (detached)
--===========================================================
local inputThread = thread.create(function()
    while state ~= "stopped" do
        local evt = {event.pull()}
        if evt[1] == "key_down" then
            local code = evt[3]
            if code == 1 then           -- Esc
                state = "stopped"
                break
            elseif code == 57 then       -- Space -> toggle pause
                if state == "playing" then
                    state = "paused"
                    io.write("Paused\n")
                elseif state == "paused" then
                    state = "playing"
                    io.write("Resumed\n")
                end
            elseif code == 21 then       -- R -> restart
                restartRequested = true
            end
        end
    end
end):detach()

--===========================================================
-- Background Thread: Prefetcher (detached)
-- Continuously fills the ring buffer from disk.
-- Keeps running even while paused — frames are cached and ready.
--===========================================================
local prefetcherThread = thread.create(function()
    while state ~= "stopped" do
        if restartRequested or ringWritePtr >= frameCount then
            -- Nothing useful to do; yield and let other threads run
            event.pull(1)
        elseif ringWritePtr - ringReadPtr >= RING_SIZE then
            -- Buffer full; wait for consumer to free a slot
            event.pull(1)
        else
            local slot = ringWritePtr % RING_SIZE + 1
            local frameData = readFrameData(ringWritePtr)
            if frameData then
                ring[slot] = frameData
                ringFrame[slot] = ringWritePtr
                ringWritePtr = ringWritePtr + 1
            else
                -- Read error; stop trying
                break
            end
        end
    end
end):detach()

--===========================================================
-- Main Render Loop
--===========================================================
io.write("\nPlaying...  [Space] pause  [Esc] stop  [R] restart\n")

while state ~= "stopped" and currentFrame < frameCount do

    -- Handle restart
    if restartRequested then
        currentFrame = 0
        ring = {}
        ringFrame = {}
        ringReadPtr = 0
        ringWritePtr = 0
        pausedDuration = 0
        startTime = computer.uptime()
        gpu.setBackground(0x000000)
        gpu.fill(1, 1, width, height, " ")
        io.write("Restarting\n")
        restartRequested = false
    end

    -- Handle pause: yield periodically while paused.
    -- Prefetcher keeps running in background, caching more frames.
    if state == "paused" then
        local pauseStart = computer.uptime()
        while state == "paused" and not restartRequested do
            event.pull(1)
        end
        pausedDuration = pausedDuration + (computer.uptime() - pauseStart)
    end

    -- Read the current frame from ring buffer, or fall back to disk
    local slot = currentFrame % RING_SIZE + 1
    local frameData
    if ringFrame[slot] == currentFrame then
        -- Cache hit: consume the frame and free the slot
        frameData = ring[slot]
        ring[slot] = nil
        ringFrame[slot] = nil
        ringReadPtr = currentFrame + 1
    else
        -- Buffer underrun: read directly from disk
        frameData = readFrameData(currentFrame)
    end

    -- Render
    if frameData then
        renderFrame(frameData)
    end
    currentFrame = currentFrame + 1

    -- Wait for the next frame's timing
    if currentFrame < frameCount then
        local expectedTime = currentFrame * interval
        local clock = computer.uptime() - pausedDuration
        local sleepTime = (startTime + expectedTime) - clock
        if sleepTime > 0 then
            -- Frame is visible during this wait.
            -- Input thread handles any events that arrive.
            event.pull(sleepTime)
        end
    end
end

-- Cleanup
file:close()
state = "stopped"  -- signal background threads to exit
gpu.setBackground(0x000000)
gpu.fill(1, 1, width, height, " ")
io.write(string.format("\nDone. Played %d/%d frames.\n", currentFrame, frameCount))
