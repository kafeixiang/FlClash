package com.follow.clash.service

import com.follow.clash.common.GlobalState
import com.follow.clash.core.Core
import com.follow.clash.service.models.Traffic
import com.follow.clash.service.models.speedText
import com.google.gson.Gson
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flow

internal val idleSpeedText = Traffic(up = 0, down = 0).speedText

private val trafficGson = Gson()

internal fun speedTexts(
    onlyStatisticsProxy: Boolean,
    readTraffic: (Boolean) -> String = Core::getTraffic,
): Flow<String> = flow {
    emit(idleSpeedText)
    while (true) {
        delay(1_000L)
        val text = runCatching {
            val raw = readTraffic(onlyStatisticsProxy)
            if (raw.isBlank()) idleSpeedText else trafficGson.fromJson(raw, Traffic::class.java).speedText
        }.onFailure { error ->
            GlobalState.log("Unable to read traffic: $error")
        }.getOrDefault(idleSpeedText)
        emit(text)
    }
}.distinctUntilChanged()
