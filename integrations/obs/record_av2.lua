-- OBS Tools > Scripts. Independent of the standard recording profile.
local obs = obslua
local output, encoder, audio, path
local cfg, hotkeys = {}, {}
local request = 0

function script_description()
    return "AnyGPU Solo AV2 — choose an output folder and an OBS mix. " ..
           "Assign Start, Stop or Toggle AV2 Recording in Settings → Hotkeys. " ..
           "MP4 is finalized on stop. OBU is video only."
end

function script_defaults(s)
    obs.obs_data_set_default_string(s, "format", "mkv")
    obs.obs_data_set_default_string(s, "preset", "quality")
    obs.obs_data_set_default_string(s, "rate_control", "CBR")
    obs.obs_data_set_default_bool(s, "audio", true)
    for key, value in pairs({bitrate=8000, qindex=110, keyint_sec=2, track=1, audio_bitrate=192}) do
        obs.obs_data_set_default_int(s, key, value)
    end
end

function script_update(s)
    for _, key in ipairs({"folder", "format", "preset", "rate_control"}) do
        cfg[key] = obs.obs_data_get_string(s, key)
    end
    for _, key in ipairs({"gpu", "bitrate", "qindex", "keyint_sec", "track", "audio_bitrate"}) do
        cfg[key] = obs.obs_data_get_int(s, key)
    end
    cfg.audio = obs.obs_data_get_bool(s, "audio")
end

local function release()
    if output then obs.obs_output_release(output) end
    if encoder then obs.obs_encoder_release(encoder) end
    if audio then obs.obs_encoder_release(audio) end
    output, encoder, audio, path = nil, nil, nil, nil
    return false
end

local function fail(msg)
    local err = output and obs.obs_output_get_last_error(output)
    if err and err ~= "" then msg = msg .. " — " .. err end
    obs.script_log(obs.LOG_ERROR, msg .. " (" .. path .. ")")
    return release()
end

local function stop()
    if not output then return false end
    if obs.obs_output_active(output) then obs.obs_output_stop(output) end
    local err = obs.obs_output_get_last_error(output)
    if err and err ~= "" then
        return fail("Recording failed. For MP4, check " .. path .. ".tmp.mkv")
    end
    obs.script_log(obs.LOG_INFO, "Stopped AV2 recording " .. path)
    return release()
end

local function start()
    if output and obs.obs_output_active(output) then return false end
    if output then stop() end
    if not cfg.folder or cfg.folder == "" then
        obs.script_log(obs.LOG_ERROR, "Choose a destination folder first.")
        return false
    end
    path = cfg.folder .. os.date("/Solo-AV2-%Y%m%d-%H%M%S.") .. cfg.format
    local s = obs.obs_data_create()
    obs.obs_data_set_string(s, "path", path)
    for _, key in ipairs({"format", "preset", "rate_control"}) do
        obs.obs_data_set_string(s, key, cfg[key])
    end
    for _, key in ipairs({"gpu", "bitrate", "qindex", "keyint_sec"}) do
        obs.obs_data_set_int(s, key, cfg[key])
    end
    encoder = obs.obs_video_encoder_create("anygpuav2_solo", "Solo AV2", s, nil)
    output = obs.obs_output_create("anygpuav2_file_output", "Solo AV2 file", s, nil)
    obs.obs_data_release(s)
    if not encoder or not output then return fail("Install the AV2 plugin and restart OBS") end
    obs.obs_encoder_set_video(encoder, obs.obs_get_video())
    obs.obs_output_set_video_encoder(output, encoder)
    if cfg.audio and cfg.format ~= "obu" then
        local mix = obs.obs_get_audio()
        if not mix then return fail("OBS audio is unavailable") end
        local a = obs.obs_data_create()
        obs.obs_data_set_int(a, "bitrate", cfg.audio_bitrate)
        audio = obs.obs_audio_encoder_create("ffmpeg_aac", "Solo AV2 AAC", a, cfg.track - 1, nil)
        obs.obs_data_release(a)
        if not audio then return fail("OBS ffmpeg_aac is unavailable") end
        obs.obs_encoder_set_audio(audio, mix)
        obs.obs_output_set_audio_encoder(output, audio, 0)
    end
    if not obs.obs_output_start(output) then return fail("Could not start AV2 recording") end
    obs.script_log(obs.LOG_INFO, "Recording " .. path .. (audio and (" — AAC mix " .. cfg.track) or " — video only"))
    return false
end

local function update()
    if encoder and obs.obs_output_active(output) then
        request = request + 1
        local s = obs.obs_encoder_get_settings(encoder)
        obs.obs_data_set_int(s, "bitrate", cfg.bitrate)
        obs.obs_data_set_int(s, "keyframe_request", request)
        obs.obs_encoder_update(encoder, s)
        obs.obs_data_release(s)
    end
    return false
end

local function toggle()
    if output and obs.obs_output_active(output) then stop() else start() end
end

function script_load(s)
    local function register(name, action)
        local key = "anygpuav2." .. name:lower()
        local function pressed(down) if down then action() end end
        local id = obs.obs_hotkey_register_frontend(key, name .. " AV2 Recording", pressed)
        hotkeys[key] = id
        local bindings = obs.obs_data_get_array(s, key)
        if bindings then
            obs.obs_hotkey_load(id, bindings)
            obs.obs_data_array_release(bindings)
        end
    end
    register("Start", start)
    register("Stop", stop)
    register("Toggle", toggle)
end

function script_save(s)
    for key, id in pairs(hotkeys) do
        local bindings = obs.obs_hotkey_save(id)
        obs.obs_data_set_array(s, key, bindings)
        obs.obs_data_array_release(bindings)
    end
end

local function visibility(p, _, s)
    local function show(key, visible)
        obs.obs_property_set_visible(obs.obs_properties_get(p, key), visible)
    end
    local container = obs.obs_data_get_string(s, "format") ~= "obu"
    local enabled = container and obs.obs_data_get_bool(s, "audio")
    show("audio", container)
    show("track", enabled)
    show("audio_bitrate", enabled)
    local cbr = obs.obs_data_get_string(s, "rate_control") == "CBR"
    show("bitrate", cbr)
    show("qindex", not cbr)
    return true
end

function script_properties()
    local p = obs.obs_properties_create()
    local function list(key, label, kind)
        return obs.obs_properties_add_list(p, key, label, obs.OBS_COMBO_TYPE_LIST, kind)
    end
    obs.obs_properties_add_path(p, "folder", "Output folder", obs.OBS_PATH_DIRECTORY, "", nil)
    local format = list("format", "Container format", obs.OBS_COMBO_FORMAT_STRING)
    obs.obs_property_list_add_string(format, "MKV (AV2 + AAC)", "mkv")
    obs.obs_property_list_add_string(format, "MP4 (AV2 + AAC)", "mp4")
    obs.obs_property_list_add_string(format, "OBU (Video Only)", "obu")
    obs.obs_properties_add_int(p, "gpu", "Vulkan GPU index", 0, 64, 1)
    local preset = list("preset", "Preset", obs.OBS_COMBO_FORMAT_STRING)
    for _, name in ipairs({"quality", "balanced", "fast"}) do
        obs.obs_property_list_add_string(preset, name, name)
    end
    local rc = list("rate_control", "Rate control", obs.OBS_COMBO_FORMAT_STRING)
    for _, name in ipairs({"CBR", "CQP"}) do obs.obs_property_list_add_string(rc, name, name) end
    obs.obs_properties_add_int(p, "bitrate", "Bitrate (kbps)", 500, 100000, 250)
    obs.obs_properties_add_int(p, "qindex", "Qindex", 1, 255, 1)
    obs.obs_properties_add_int(p, "keyint_sec", "Keyframe interval (sec, 0 = auto)", 0, 10, 1)
    local enable = obs.obs_properties_add_bool(p, "audio", "Enable audio")
    obs.obs_properties_add_int(p, "track", "Audio track", 1, 6, 1)
    local br = list("audio_bitrate", "Audio bitrate (kbps)", obs.OBS_COMBO_FORMAT_INT)
    for _, n in ipairs({128, 192, 256, 320}) do obs.obs_property_list_add_int(br, tostring(n), n) end
    for _, prop in ipairs({format, rc, enable}) do obs.obs_property_set_modified_callback(prop, visibility) end
    obs.obs_properties_add_button(p, "start_av2", "Start AV2", start)
    obs.obs_properties_add_button(p, "update_av2", "Apply bitrate + force keyframe", update)
    obs.obs_properties_add_button(p, "stop_av2", "Stop AV2", stop)
    return p
end

function script_unload() stop() end
