#!lua name=smartpot
-- Funciones atómicas de SmartPot para Valkey
-- 1. deadband_check_and_update: Compara la telemetría con la línea base en caché y actualiza si se supera el delta.
-- 2. mqtt_dedup_and_rate_limit: Límite de tasa GCRA (cubo con fugas) y deduplicación de secuencia de paquetes.

local function deadband_check_and_update(keys, args)
    local key = keys[1]
    local temp = tonumber(args[1])
    local rh = tonumber(args[2])
    local ph = tonumber(args[3])
    local tds = tonumber(args[4])
    local moisture = tonumber(args[5])
    local max_age = tonumber(args[6]) or 60.0
    local now = tonumber(args[7]) or os.time()

    local prev = redis.call('HMGET', key, 't', 'rh', 'ph', 'tds', 'm', 'ts')
    local prev_t = tonumber(prev[1])
    local prev_rh = tonumber(prev[2])
    local prev_ph = tonumber(prev[3])
    local prev_tds = tonumber(prev[4])
    local prev_m = tonumber(prev[5])
    local prev_ts = tonumber(prev[6])

    local update = false
    if not prev_ts or (now - prev_ts) >= max_age then
        update = true
    elseif (temp and not prev_t) or (rh and not prev_rh) or (ph and not prev_ph)
        or (tds and not prev_tds) or (moisture and not prev_m) then
        -- Una métrica opcional que aparece por primera vez siempre actualiza la línea base.
        update = true
    elseif prev_t and temp and math.abs(temp - prev_t) >= 0.1 then
        update = true
    elseif prev_rh and rh and math.abs(rh - prev_rh) >= 0.4 then
        update = true
    elseif prev_ph and ph and math.abs(ph - prev_ph) >= 0.03 then
        update = true
    elseif prev_tds and tds and math.abs(tds - prev_tds) >= 15.0 then
        update = true
    elseif prev_m and moisture and math.abs(moisture - prev_m) >= 0.5 then
        update = true
    end

    if update then
        -- Solo persiste métricas presentes y elimina las ausentes para no corromper la banda muerta con 0.0 (H14).
        local fields = { 't', 'rh', 'ph', 'tds', 'm' }
        local values = { temp, rh, ph, tds, moisture }
        local hset_args = { 'ts', tostring(now) }
        local hdel_args = {}
        for i = 1, #fields do
            if values[i] ~= nil then
                table.insert(hset_args, fields[i])
                table.insert(hset_args, tostring(values[i]))
            else
                table.insert(hdel_args, fields[i])
            end
        end
        redis.call('HSET', key, unpack(hset_args))
        if #hdel_args > 0 then
            redis.call('HDEL', key, unpack(hdel_args))
        end
        redis.call('EXPIRE', key, math.max(300, math.floor(max_age * 2)))
        return 1
    end

    return 0
end

local function mqtt_dedup_and_rate_limit(keys, args)
    local dedup_key = keys[1]
    local gcra_key = keys[2]
    local seq_id = args[1]
    local rate = tonumber(args[2]) or 10.0
    local burst = tonumber(args[3]) or 20.0
    local now = tonumber(args[4]) or os.time()

    -- Verificación de deduplicación
    if seq_id and seq_id ~= '' and seq_id ~= '0' then
        local exists = redis.call('EXISTS', dedup_key)
        if exists == 1 then
            return 2 -- Paquete duplicado detectado
        end
    end

    -- Cubo con fugas GCRA
    local emission_interval = 1.0 / rate
    local delay_tolerance = burst * emission_interval
    local tat = tonumber(redis.call('GET', gcra_key)) or now

    local new_tat = math.max(tat, now) + emission_interval
    local allow_at = new_tat - delay_tolerance

    if now < allow_at then
        return 0 -- Límite de tasa excedido
    end

    redis.call('SET', gcra_key, tostring(new_tat), 'EX', math.ceil(delay_tolerance + 10))

    if seq_id and seq_id ~= '' and seq_id ~= '0' then
        redis.call('SET', dedup_key, '1', 'EX', 60)
    end

    return 1 -- Permitido
end

redis.register_function('deadband_check_and_update', deadband_check_and_update)
redis.register_function('mqtt_dedup_and_rate_limit', mqtt_dedup_and_rate_limit)
