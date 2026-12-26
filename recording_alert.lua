-- RecordingAlert · Windows / OBS Studio 33 / LuaJIT
-- Keep Beep/ next to this file. No hotkey registration or OBS output changes.
local obs, ffi, bit = obslua, require("ffi"), require("bit")
local win, mm = ffi.load("kernel32"), ffi.load("winmm")
ffi.cdef[[
int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char*, int, wchar_t*, int);
void* __stdcall CreateFileW(const wchar_t*, unsigned long, unsigned long, void*, unsigned long, unsigned long, void*);
int __stdcall CloseHandle(void*);
int __stdcall SetFilePointerEx(void*, int64_t, int64_t*, unsigned long);
int __stdcall ReadFile(void*, void*, unsigned long, unsigned long*, void*);
unsigned long __stdcall GetCurrentProcessId(void);
typedef struct {
    uint16_t tag, channels;
    uint32_t rate, bytes_per_sec;
    uint16_t align, bits, extra;
} RA_FORMAT;
typedef struct {
    void *data;
    uint32_t length, recorded;
    uintptr_t user;
    volatile uint32_t flags;
    uint32_t loops;
    void *next;
    uintptr_t reserved;
} RA_HEADER;
unsigned int __stdcall waveOutOpen(void**, unsigned int, const RA_FORMAT*, uintptr_t, uintptr_t, unsigned int);
unsigned int __stdcall waveOutPrepareHeader(void*, RA_HEADER*, unsigned int);
unsigned int __stdcall waveOutWrite(void*, RA_HEADER*, unsigned int);
unsigned int __stdcall waveOutUnprepareHeader(void*, RA_HEADER*, unsigned int);
unsigned int __stdcall waveOutReset(void*);
unsigned int __stdcall waveOutClose(void*);
int __stdcall PlaySoundW(const wchar_t*, void*, unsigned int);
]]

local names = {"start", "pause", "resume", "chapter", "stop"}
local labels = {start="开始录制", pause="暂停录制", resume="恢复录制", chapter="添加章节标记", stop="停止录制"}
local sounds, playing, devices = {}, {}, {}
local active, paused, stopping, debug_log = false, false, false, false
local log, remainder = nil, ""
local hsize = ffi.sizeof("RA_HEADER")
local function trace(s)
    if debug_log then print(s) end
end

local function wide(path)
    path = path:gsub("/", "\\")
    local w = ffi.new("wchar_t[?]", #path + 1)
    if win.MultiByteToWideChar(65001, 8, path, -1, w, #path + 1) == 0 then return nil end
    return w
end

local function open_read(path)
    if not path then return end
    -- GENERIC_READ, share read/write/delete, OPEN_EXISTING
    local f = win.CreateFileW(path, 0x80000000, 7, nil, 3, 0x80, nil)
    if f ~= ffi.cast("void*", -1) then return f end
end

local function seek(f, offset, origin)
    local pos = ffi.new("int64_t[1]")
    if win.SetFilePointerEx(f, offset, pos, origin) ~= 0 then return tonumber(pos[0]) end
end

local function read(f, buf, size)
    local n = ffi.new("unsigned long[1]")
    if win.ReadFile(f, buf, size, n, nil) ~= 0 then return tonumber(n[0]) end
end

-- Walk the RIFF chunks instead of assuming that audio starts at byte 44.
local function load_pcm(path)
    local f = open_read(path)
    if not f then return end
    local size = seek(f, 0, 2)
    local b
    if size and size >= 44 and size <= 4194304 and seek(f, 0, 0) then
        b = ffi.new("uint8_t[?]", size)
        if read(f, b, size) ~= size then b = nil end
    end
    win.CloseHandle(f)
    if not b or ffi.string(b,4) ~= "RIFF" or ffi.string(b+8,4) ~= "WAVE" then return end
    local fmt, pos, length, i = ffi.new("RA_FORMAT"), nil, nil, 12
    while i+8 <= size do
        local id = ffi.string(b+i,4)
        local n = b[i+4] + b[i+5]*256 + b[i+6]*65536 + b[i+7]*16777216
        i = i + 8
        if n > size-i then return end
        if id == "fmt " and n >= 16 then ffi.copy(fmt,b+i,16) end
        if id == "data" then pos, length = i, n end
        i = i + n + (n%2)
    end
    if not pos or length == 0 or fmt.tag ~= 1 or fmt.bits ~= 16
        or (fmt.channels ~= 1 and fmt.channels ~= 2) or fmt.align ~= 2*fmt.channels
        or fmt.rate < 8000 or fmt.rate > 192000 or fmt.bytes_per_sec ~= fmt.rate*fmt.align
        or length%fmt.align ~= 0 then return end
    -- Give an idle output device 90 ms to wake before the short switch clicks.
    local pad = math.floor(fmt.rate*0.09)*fmt.align
    local pcm = ffi.new("uint8_t[?]", length+pad)
    ffi.copy(pcm+pad,b+pos,length)
    return {fmt=fmt, data=pcm, size=length+pad}
end

-- Opening a new audio endpoint on the OBS video thread can cost several
-- frames. Keep two idle lanes for the supplied PCM format and allow overlap.
local function new_device(fmt)
    local out = ffi.new("void*[1]")
    local err = mm.waveOutOpen(out,0xffffffff,fmt,0,0,0)
    if err ~= 0 then return nil,err end
    local d = {handle=out[0], rate=fmt.rate, channels=fmt.channels, busy=false}
    devices[#devices+1] = d
    return d,0
end

local function get_device(fmt)
    for _,d in ipairs(devices) do
        if not d.busy and d.rate == fmt.rate and d.channels == fmt.channels then
            return d,0
        end
    end
    if #devices < 3 then return new_device(fmt) end
    return nil,-2
end

local function close_device(d)
    mm.waveOutClose(d.handle)
    for i,v in ipairs(devices) do
        if v == d then table.remove(devices,i) break end
    end
end

local function cleanup(force)
    for i = #playing, 1, -1 do
        local p = playing[i]
        if force then mm.waveOutReset(p.device.handle) end
        if force or bit.band(p.header.flags,1) ~= 0 then -- WHDR_DONE
            local code = mm.waveOutUnprepareHeader(p.device.handle,p.header,hsize)
            if code == 0 or force then
                p.device.busy = false
                if not force then trace("done " .. p.name) end
                table.remove(playing,i)
            end
        end
    end
end

local function play(name)
    local s = sounds[name]
    if not s then return end
    local code = -1
    local pcm = s.pcm
    if pcm then
        cleanup(false)
        local d
        d,code = get_device(pcm.fmt)
        if d then
            local h = ffi.new("RA_HEADER")
            h.data, h.length = pcm.data, pcm.size
            code = mm.waveOutPrepareHeader(d.handle,h,hsize)
            if code == 0 then
                code = mm.waveOutWrite(d.handle,h,hsize)
                if code == 0 then
                    -- Pin the PCM and header until the driver returns this exact buffer.
                    d.busy = true
                    playing[#playing+1] = {device=d,header=h,pcm=pcm,name=name}
                    trace("play " .. name)
                    return
                end
                mm.waveOutUnprepareHeader(d.handle,h,hsize)
            end
            close_device(d)
        end
    end
    -- Fallback for other WAV encodings, or if the preferred device is unavailable.
    local ok = s.path and mm.PlaySoundW(s.path,nil,0x20003) ~= 0
    print(("%s | waveOut=%d | PlaySoundW=%s | %s"):format(
        labels[name], code, ok and "OK" or "FAILED", s.file))
end

-- OBS 33 exposes no frontend chapter event. The hybrid muxer reports the
-- chapter at the corresponding video frame. Only follow this process's log.
local chunk = ffi.new("uint8_t[16384]")
local function locate_log()
    local cfg = obs.obs_frontend_get_app_config()
    local root = cfg and obs.config_get_string(cfg,"Locations","Configuration")
    if not root or root == "" then root = os.getenv("APPDATA") end
    if not root then return end
    local folder = root .. "/obs-studio/logs/"
    local dir = obs.os_opendir(folder)
    if not dir then return end
    local files = {}
    while true do
        local e = obs.os_readdir(dir)
        if not e then break end
        local name = e.d_name
        if name:match("^%d%d%d%d%-%d%d%-%d%d %d%d%-%d%d%-%d%d.*%.txt$") then
            files[#files+1] = name
        end
    end
    obs.os_closedir(dir)
    table.sort(files)
    local mark = ("RecordingAlert ready [%d/%s]"):format(win.GetCurrentProcessId(), tostring(obs.os_gettime_ns()))
    print(mark)
    for i = #files,1,-1 do
        local f = open_read(wide(folder..files[i]))
        if f then
            local size = seek(f,0,2)
            if size and seek(f,math.max(0,size-16384),0) then
                local n = read(f,chunk,16384)
                if n and ffi.string(chunk,n):find(mark,1,true) then
                    trace("chapter log " .. files[i])
                    return f
                end
            end
            win.CloseHandle(f)
        end
    end
end

local function start_log()
    if not log then
        local ok, result = pcall(locate_log)
        if ok then log = result else print(tostring(result)) end
    end
    remainder = ""
    if not log or not seek(log,0,2) then
        print("无法定位本次 OBS 日志，章节提示音暂不可用。")
    end
end

local function check_chapters()
    if not log then return end
    -- Bounded work per tick; preserve partial lines across reads.
    for _=1,4 do
        local n = read(log,chunk,16384)
        if not n then
            win.CloseHandle(log)
            log = nil
            print("无法读取 OBS 日志，章节提示音将于下次录制重试。")
            return
        end
        if n == 0 then return end
        local data = remainder .. ffi.string(chunk,n)
        local at = 1
        while true do
            local last = data:find("\n",at,true)
            if not last then break end
            local line = data:sub(at,last-1)
            local kind,output = line:match("^%d+:%d+:%d+%.%d+: %[(%w+) output: '([^']+)'%] Adding chapter \".*\" at %d+:%d+:%d+%.%d+%s*$")
            if (kind=="mp4" or kind=="mov") and (output=="simple_file_output" or output=="adv_file_output") then
                play("chapter")
            end
            at = last+1
        end
        remainder = data:sub(at):sub(-16384)
        if n < 16384 then return end
    end
end

local function set_pause(value)
    if active and not stopping and paused ~= value then
        paused = value
        play(value and "pause" or "resume")
    end
end

local function on_event(e)
    if e == obs.OBS_FRONTEND_EVENT_RECORDING_STARTED then
        active, paused, stopping = true, false, false
        play("start")
        start_log()
    elseif e == obs.OBS_FRONTEND_EVENT_RECORDING_PAUSED then
        set_pause(true)
    elseif e == obs.OBS_FRONTEND_EVENT_RECORDING_UNPAUSED then
        set_pause(false)
    elseif e == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPING then
        stopping = true
    elseif e == obs.OBS_FRONTEND_EVENT_RECORDING_STOPPED then
        if active then check_chapters() end
        active, paused, stopping = false, false, false
        play("stop")
    end
end

local function tick()
    cleanup(false)
    if not active then return end
    if not stopping and obs.obs_frontend_recording_active() then
        set_pause(obs.obs_frontend_recording_paused())
    end
    check_chapters()
end

function script_description()
    return [[<b>RecordingAlert · Steam 提示音</b><br>保留 OBS 原有快捷键。录制章节提示适用于混合 MP4 / MOV，依照本次 OBS 日志触发。<br>点击下方按钮仅试听，不会操作录制。]]
end

function script_properties()
    local p = obs.obs_properties_create()
    for _,id in ipairs(names) do
        local name = id
        obs.obs_properties_add_button(p,"test_"..name,"试听 · "..labels[name],
            function() play(name) return false end)
    end
    obs.obs_properties_add_bool(p,"debug_log","在 OBS 日志中记录播放与完成状态")
    return p
end

function script_update(settings)
    debug_log = obs.obs_data_get_bool(settings,"debug_log")
end

function script_load(settings)
    script_update(settings)
    for _,name in ipairs(names) do
        local file = script_path() .. "Beep/" .. name .. ".wav"
        local path = wide(file)
        local pcm = load_pcm(path)
        sounds[name] = {path=path, file=file, pcm=pcm}
        if not pcm then print("无法预加载 PCM 音效，将尝试系统播放：" .. file) end
    end
    if sounds.start.pcm then
        for i=1,2 do
            if not new_device(sounds.start.pcm.fmt) then break end
        end
    end
    obs.obs_frontend_add_event_callback(on_event)
    active = obs.obs_frontend_recording_active()
    paused = active and obs.obs_frontend_recording_paused()
    if active then start_log() end
    obs.timer_add(tick,80)
end

function script_unload()
    obs.timer_remove(tick)
    if obs.obs_frontend_remove_event_callback then obs.obs_frontend_remove_event_callback(on_event) end
    if log then win.CloseHandle(log) log = nil end
    cleanup(true)
    for i=#devices,1,-1 do close_device(devices[i]) end
end
